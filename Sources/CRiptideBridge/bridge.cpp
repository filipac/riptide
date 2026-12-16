// libtorrent bridge. Keeps a map of torrent id (hex info-hash) -> handle and
// translates libtorrent's C++ types into the plain C structs in riptide_bridge.h.
#include "riptide_bridge.h"

#include <libtorrent/add_torrent_params.hpp>
#include <libtorrent/alert_types.hpp>
#include <libtorrent/announce_entry.hpp>
#include <libtorrent/bencode.hpp>
#include <libtorrent/create_torrent.hpp>
#include <libtorrent/extensions.hpp>
#include <libtorrent/ip_filter.hpp>
#include <libtorrent/load_torrent.hpp>
#include <libtorrent/magnet_uri.hpp>
#include <libtorrent/peer_connection_handle.hpp>
#include <libtorrent/peer_info.hpp>
#include <libtorrent/read_resume_data.hpp>
#include <libtorrent/session.hpp>
#include <libtorrent/session_params.hpp>
#include <TargetConditionals.h>
#include <libtorrent/pread_disk_io.hpp>
#include <libtorrent/session_stats.hpp>
#include <libtorrent/settings_pack.hpp>
#include <libtorrent/torrent_handle.hpp>
#include <libtorrent/torrent_info.hpp>
#include <libtorrent/torrent_status.hpp>
#include <libtorrent/version.hpp>
#include <libtorrent/write_resume_data.hpp>

#include <sys/stat.h>

#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

namespace lt = libtorrent;
namespace fs = std::filesystem;

struct rt_settings {
    lt::settings_pack pack;
};

/// The client name peers on the local network see in the extension handshake ("v"), instead of the identity
/// trackers and internet peers get. Shared with the plugin below (network thread), hence the mutex.
struct lan_identity {
    std::mutex mu;
    std::string name;         // empty = same name for everyone
    lt::ip_filter classes;    // the session's peer class filter
    std::uint32_t local_mask = 1u << static_cast<std::uint32_t>(lt::session::local_peer_class_id);
};

struct rt_session {
    std::unique_ptr<lt::session> ses;
    fs::path state_dir;
    fs::path resume_dir;
    std::mutex mu;
    std::unordered_map<std::string, lt::torrent_handle> torrents;
    // The hash preferred by libtorrent can change when a magnet gets metadata.
    // A handle identifies the same torrent even in the final removal alert.
    std::map<lt::torrent_handle, std::string> ids;
    /// .torrent fields libtorrent 2.x keeps outside torrent_info (only resume data has them): for exports.
    struct extras_t { std::string comment, created_by; std::int64_t creation_date = 0; };
    std::unordered_map<std::string, extras_t> extras;
    std::shared_ptr<lan_identity> lan = std::make_shared<lan_identity>();
    int dht_nodes_idx = -1;
    int sent_payload_idx = -1, recv_payload_idx = -1, sent_idx = -1, recv_idx = -1, peers_idx = -1;
};

namespace {

void set_err(char *err, size_t len, std::string const &msg) {
    if (err && len > 0) std::snprintf(err, len, "%s", msg.c_str());
}

std::string hex(lt::sha1_hash const &h) {
    static char const digits[] = "0123456789abcdef";
    std::string out;
    out.reserve(40);
    for (auto it = h.begin(); it != h.end(); ++it) {
        auto const b = static_cast<unsigned char>(*it);
        out.push_back(digits[b >> 4]);
        out.push_back(digits[b & 0xf]);
    }
    return out;
}

std::string id_of(lt::info_hash_t const &ih) { return hex(ih.get_best()); }

bool read_file(fs::path const &p, std::vector<char> &out) {
    std::ifstream f(p, std::ios::binary);
    if (!f) return false;
    f.seekg(0, std::ios::end);
    auto const size = f.tellg();
    if (size < 0) return false;
    out.resize(static_cast<size_t>(size));
    f.seekg(0);
    f.read(out.data(), size);
    return bool(f);
}

/// Writes to <p>.tmp and renames it over p, so a failed write (e.g. a full disk) never replaces a good file.
/// The close is checked too: that's where the buffered data is flushed and "no space" shows up.
bool write_file_atomic(fs::path const &p, std::vector<char> const &buf) {
    fs::path tmp = p;
    tmp += ".tmp";
    std::error_code ec;
    bool ok = false;
    {
        std::ofstream f(tmp, std::ios::binary | std::ios::trunc);
        if (f) {
            f.write(buf.data(), static_cast<std::streamsize>(buf.size()));
            f.close();
            ok = !f.fail();
        }
    }
    if (ok) {
        fs::rename(tmp, p, ec);
        if (!ec) return true;
    }
    fs::remove(tmp, ec);
    return false;
}

lt::torrent_handle find(rt_session *s, const char *id) {
    if (!s || !id) return {};
    std::lock_guard<std::mutex> lock(s->mu);
    auto it = s->torrents.find(id);
    return it == s->torrents.end() ? lt::torrent_handle() : it->second;
}

std::string active_id(rt_session *s, lt::torrent_handle const &handle) {
    std::lock_guard<std::mutex> lock(s->mu);
    auto const it = s->ids.find(handle);
    if (it == s->ids.end()) return {};
    auto const active = s->torrents.find(it->second);
    return active != s->torrents.end() && active->second == handle ? it->second : std::string{};
}

fs::path resume_path(rt_session *s, std::string const &id) { return s->resume_dir / (id + ".fastresume"); }

// Older versions could write a second resume record when a v1 magnet acquired
// hybrid metadata. Only migrate an exact, verified pair in our own directory.
bool is_magnet_stub(fs::path const &path, lt::sha1_hash const &hash) {
    std::error_code file_error;
    if (!fs::is_regular_file(fs::symlink_status(path, file_error))) return false;
    std::vector<char> buf;
    if (!read_file(path, buf)) return false;
    lt::error_code ec;
    auto const params = lt::read_resume_data(lt::span<char const>(buf.data(), static_cast<std::ptrdiff_t>(buf.size())), ec);
    return !ec && !params.ti && !params.info_hashes.has_v2() && params.info_hashes.v1 == hash;
}

// Keep a v1 magnet's original id when hybrid metadata confirms its filename.
// The first restore pass also handles pairs left behind by older versions.
std::string resume_id(rt_session *s, rt_add_params const &p, lt::add_torrent_params const &atp) {
    auto const hashes = atp.ti ? atp.ti->info_hashes() : atp.info_hashes;
    auto const id = id_of(hashes);
    if (!hashes.has_v1() || !hashes.has_v2()) return id;
    auto const original = hex(hashes.v1);
    auto const file = fs::path(p.resume_file);
    if (file.stem() == original) return original;
    if (!p.restoring_library || !atp.ti || file.filename() != resume_path(s, id).filename()) return id;

    auto const stub = resume_path(s, original);
    std::lock_guard<std::mutex> lock(s->mu);
    if (!is_magnet_stub(stub, hashes.v1) || !fs::equivalent(file.parent_path(), s->resume_dir)
        || !fs::is_regular_file(fs::symlink_status(file))) return id;
    // Keep an inactive backup and replace the old record atomically. A crash
    // before the rename is safe to retry, and both hashes have been checked.
    fs::copy_file(stub, stub.string() + ".legacy", fs::copy_options::skip_existing);
    fs::rename(file, stub);
    return original;
}

void write_resume(rt_session *s, lt::save_resume_data_alert const *a) {
    auto const id = active_id(s, a->handle);
    if (id.empty()) return;
    auto const data = lt::write_resume_data_buf(a->params);
    // Serialize the final write with removal. An old alert must never overwrite
    // a new torrent added under the same id.
    std::lock_guard<std::mutex> lock(s->mu);
    auto const it = s->torrents.find(id);
    if (it != s->torrents.end() && it->second == a->handle)
        write_file_atomic(resume_path(s, id), data);
}

void apply_required(lt::settings_pack &p) {
    p.set_int(lt::settings_pack::alert_mask,
              lt::alert_category::error | lt::alert_category::status | lt::alert_category::storage |
                  lt::alert_category::port_mapping | lt::alert_category::tracker);
    p.set_int(lt::settings_pack::alert_queue_size, 20000);
    // Never silently move off the configured port (neither to port+1 nor to an OS-chosen
    // port): the user forwards one specific port, so a collision must surface as an error.
    p.set_int(lt::settings_pack::max_retry_port_bind, 0);
    p.set_bool(lt::settings_pack::listen_system_port_fallback, false);
}

bool all_files_present(lt::torrent_info const &ti, std::string const &save_path,
                       std::map<lt::file_index_t, std::string> const &renamed) {
    auto const &files = ti.files();
    for (auto const i : files.file_range()) {
        if (files.pad_file_at(i)) continue;
        if (files.file_size(i) == 0) continue;
        auto const it = renamed.find(i);
        std::string const rel = it != renamed.end() ? it->second : files.file_path(i);
        fs::path const full = fs::path(save_path) / rel;
        struct stat sb {};
        if (::stat(full.c_str(), &sb) != 0) return false;
        if (!S_ISREG(sb.st_mode) || sb.st_size != files.file_size(i)) return false;
    }
    return true;
}

int socket_kind(lt::socket_type_t t) {
    switch (t) {
    case lt::socket_type_t::tcp:
    case lt::socket_type_t::tcp_ssl: return RT_SOCKET_TCP;
    case lt::socket_type_t::utp:
    case lt::socket_type_t::utp_ssl: return RT_SOCKET_UTP;
    default: return RT_SOCKET_OTHER;
    }
}

int real_file_count(lt::torrent_info const &ti) {
    auto const &files = ti.files();
    int n = 0;
    for (auto const i : files.file_range())
        if (!files.pad_file_at(i)) ++n;
    return n;
}

std::string addr_string(lt::address const &a) {
    if (a.is_unspecified()) return a.is_v6() ? "::" : "0.0.0.0";
    if (a.is_v6()) {
        auto v6 = a.to_v6();
        v6.scope_id(0);
        return v6.to_string();
    }
    return a.to_string();
}

/// libtorrent's default peer class filter (session_impl::init_peer_class_filter): everything in the global class,
/// private / link-local / loopback in the local class (no global rate limits, extra connections), plus extra
/// ranges (e.g. the ISP's global IPv6 /64 the LAN shares).
lt::ip_filter peer_class_filter(const char *const *firsts, const char *const *lasts, int count, int *applied) {
    std::uint32_t const global = 1u << static_cast<std::uint32_t>(lt::session::global_peer_class_id);
    std::uint32_t const local = 1u << static_cast<std::uint32_t>(lt::session::local_peer_class_id);
    static char const *const defaults[][2] = {
        {"10.0.0.0", "10.255.255.255"}, {"172.16.0.0", "172.31.255.255"}, {"192.168.0.0", "192.168.255.255"},
        {"169.254.0.0", "169.254.255.255"}, {"127.0.0.0", "127.255.255.255"},
        {"fc00::", "fdff:ffff:ffff:ffff:ffff:ffff:ffff:ffff"}, {"fe80::", "febf:ffff:ffff:ffff:ffff:ffff:ffff:ffff"},
        {"::1", "::1"},
    };
    lt::ip_filter filter;
    filter.add_rule(lt::make_address("0.0.0.0"), lt::make_address("255.255.255.255"), global);
    filter.add_rule(lt::make_address("::"), lt::make_address("ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff"), global);
    for (auto const &r : defaults) filter.add_rule(lt::make_address(r[0]), lt::make_address(r[1]), local);
    int n = 0;
    for (int i = 0; i < count; ++i) {
        if (!firsts[i] || !lasts[i]) continue;
        lt::error_code e1, e2;
        auto a = lt::make_address(firsts[i], e1);
        auto b = lt::make_address(lasts[i], e2);
        if (e1 || e2 || a.is_v4() != b.is_v4()) continue;
        if (b < a) std::swap(a, b);
        try {
            filter.add_rule(a, b, local);
            ++n;
        } catch (...) {
        }
    }
    if (applied) *applied = n;
    return filter;
}

/// Sends `lan_identity::name` as the extension handshake's client name to peers in the local peer class.
/// libtorrent fills "v" from user_agent / handshake_client_version first, then lets plugins edit the handshake.
/// The peer ID (-qB…) is per torrent and stays as it is.
struct lan_name_peer final : lt::peer_plugin {
    std::shared_ptr<lan_identity> id;
    lt::address remote;
    lan_name_peer(std::shared_ptr<lan_identity> i, lt::address r) : id(std::move(i)), remote(std::move(r)) {}
    void add_handshake(lt::entry &h) override {
        std::lock_guard<std::mutex> lock(id->mu);
        if (!id->name.empty() && (id->classes.access(remote) & id->local_mask)) h["v"] = id->name;
    }
};

struct lan_name_torrent final : lt::torrent_plugin {
    std::shared_ptr<lan_identity> id;
    explicit lan_name_torrent(std::shared_ptr<lan_identity> i) : id(std::move(i)) {}
    std::shared_ptr<lt::peer_plugin> new_connection(lt::peer_connection_handle const &pc) override {
        if (pc.type() != lt::connection_type::bittorrent) return nullptr;
        return std::make_shared<lan_name_peer>(id, pc.remote().address());
    }
};

struct lan_name_plugin final : lt::plugin {
    std::shared_ptr<lan_identity> id;
    explicit lan_name_plugin(std::shared_ptr<lan_identity> i) : id(std::move(i)) {}
    std::shared_ptr<lt::torrent_plugin> new_torrent(lt::torrent_handle const &, lt::client_data_t) override {
        return std::make_shared<lan_name_torrent>(id);
    }
};

} // namespace

extern "C" {

/* ===== Settings ===== */

rt_settings *rt_settings_create(void) { return new rt_settings(); }
void rt_settings_destroy(rt_settings *p) { delete p; }

bool rt_settings_set(rt_settings *p, const char *name, const char *value) {
    if (!p || !name || !value) return false;
    int const idx = lt::setting_by_name(name);
    if (idx < 0) return false;
    switch (idx & lt::settings_pack::type_mask) {
    case lt::settings_pack::string_type_base: p->pack.set_str(idx, value); return true;
    case lt::settings_pack::int_type_base: {
        char *end = nullptr;
        long const v = std::strtol(value, &end, 10);
        if (end == value || *end != '\0') return false;
        p->pack.set_int(idx, static_cast<int>(v));
        return true;
    }
    case lt::settings_pack::bool_type_base:
        if (!std::strcmp(value, "true") || !std::strcmp(value, "1")) p->pack.set_bool(idx, true);
        else if (!std::strcmp(value, "false") || !std::strcmp(value, "0")) p->pack.set_bool(idx, false);
        else return false;
        return true;
    default: return false;
    }
}

/* ===== Session ===== */

rt_session *rt_session_create(const char *state_dir, const rt_settings *settings, char *err, size_t err_len) {
    try {
        auto s = std::make_unique<rt_session>();
        s->state_dir = state_dir;
        s->resume_dir = s->state_dir / "resume";
        std::error_code ec;
        fs::create_directories(s->resume_dir, ec);
        if (ec) {
            set_err(err, err_len, "can't create " + s->resume_dir.string() + ": " + ec.message());
            return nullptr;
        }

        lt::session_params params;
        std::vector<char> buf;
        if (read_file(s->state_dir / "session.state", buf) && !buf.empty()) {
            try {
                params = lt::read_session_params(lt::span<char const>(buf.data(), static_cast<std::ptrdiff_t>(buf.size())),
                                                 lt::session::save_dht_state);
            } catch (...) {
                params = lt::session_params();
            }
        }
        if (settings) params.settings = settings->pack;
        apply_required(params.settings);
        // Multi-threaded pread/pwrite disk I/O (libtorrent 2.1's default wherever pread exists, macOS included;
        // explicit so a future default can't switch it). Not mmap: on iPadOS dirty mapped pages count toward the
        // app's memory limit and external drives may not support it. Not posix_disk_io: it's single-threaded
        // (every write and piece hash on the network thread); the iPad ran it in the background at about half speed.
        params.disk_io_constructor = lt::pread_disk_io_constructor;

        s->lan->classes = peer_class_filter(nullptr, nullptr, 0, nullptr);
        params.extensions.push_back(std::make_shared<lan_name_plugin>(s->lan));
        s->ses = std::make_unique<lt::session>(std::move(params));
        s->dht_nodes_idx = lt::find_metric_idx("dht.dht_nodes");
        s->sent_payload_idx = lt::find_metric_idx("net.sent_payload_bytes");
        s->recv_payload_idx = lt::find_metric_idx("net.recv_payload_bytes");
        s->sent_idx = lt::find_metric_idx("net.sent_bytes");
        s->recv_idx = lt::find_metric_idx("net.recv_bytes");
        s->peers_idx = lt::find_metric_idx("peer.num_peers_connected");
        return s.release();
    } catch (std::exception const &e) {
        set_err(err, err_len, e.what());
        return nullptr;
    }
}

void rt_session_destroy(rt_session *s) {
    if (!s) return;
    try {
        s->ses->pause();
        // TorrentSession.close has drained all callers. Take one final snapshot per
        // handle: pending periodic save alerts may predate the user's last changes.
        for (auto const &[id, h] : s->torrents) {
            try {
                if (!h.is_valid()) continue;
                auto const params = h.get_resume_data(lt::torrent_handle::save_info_dict);
                if (!params.info_hashes.has_v1() && !params.info_hashes.has_v2()) continue;
                write_file_atomic(resume_path(s, id), lt::write_resume_data_buf(params));
            } catch (std::exception const &) {
                // Keep the previous file and continue saving the other torrents.
            }
        }
        auto const state = lt::write_session_params_buf(s->ses->session_state(lt::session::save_dht_state),
                                                        lt::session::save_dht_state);
        write_file_atomic(s->state_dir / "session.state", state);
    } catch (...) {
    }
    s->ses.reset();
    delete s;
}

void rt_session_apply_settings(rt_session *s, const rt_settings *p) {
    if (!s || !p) return;
    lt::settings_pack pack = p->pack;
    apply_required(pack);
    s->ses->apply_settings(std::move(pack));
}

void rt_session_reopen_sockets(rt_session *s) {
    if (s) s->ses->reopen_network_sockets();
}

int rt_session_listen_port(rt_session *s) { return s ? s->ses->listen_port() : 0; }
bool rt_session_is_listening(rt_session *s) { return s && s->ses->is_listening(); }
void rt_session_request_stats(rt_session *s) {
    if (s) s->ses->post_session_stats();
}

void rt_session_save_resume_data(rt_session *s, bool only_if_modified) {
    if (!s) return;
    std::vector<lt::torrent_handle> handles;
    {
        std::lock_guard<std::mutex> lock(s->mu);
        for (auto const &kv : s->torrents) handles.push_back(kv.second);
    }
    auto flags = lt::torrent_handle::save_info_dict;
    if (only_if_modified) flags |= lt::torrent_handle::only_if_modified;
    for (auto const &h : handles)
        if (h.is_valid()) h.save_resume_data(flags);
}

const char *rt_libtorrent_version(void) { return LIBTORRENT_VERSION; }

/* ===== Torrents ===== */

int rt_session_add_torrent(rt_session *s, const rt_add_params *p, char *out_id, bool *used_seed_mode, char *err,
                           size_t err_len) {
    if (used_seed_mode) *used_seed_mode = false;
    if (!s || !p) return RT_ADD_ERROR;

    lt::add_torrent_params atp;
    bool from_resume = false;
    std::string id;
    try {
        if (p->resume_file && *p->resume_file) {
            std::vector<char> buf;
            if (!read_file(p->resume_file, buf)) {
                set_err(err, err_len, std::string("can't read ") + p->resume_file);
                return RT_ADD_ERROR;
            }
            lt::error_code ec;
            atp = lt::read_resume_data(lt::span<char const>(buf.data(), static_cast<std::ptrdiff_t>(buf.size())), ec);
            if (ec) {
                set_err(err, err_len, ec.message());
                return RT_ADD_ERROR;
            }
            from_resume = true;
            if (p->restoring_library && !atp.ti && atp.info_hashes.has_v1() && !atp.info_hashes.has_v2())
                return RT_ADD_DEFERRED;
        } else if (p->torrent_file && *p->torrent_file) {
            atp = lt::load_torrent_file(p->torrent_file);
        } else if (p->magnet_uri && *p->magnet_uri) {
            lt::error_code ec;
            atp = lt::parse_magnet_uri(p->magnet_uri, ec);
            if (ec) {
                set_err(err, err_len, "invalid magnet link: " + ec.message());
                return RT_ADD_ERROR;
            }
        } else {
            set_err(err, err_len, "no torrent file, magnet link or resume file given");
            return RT_ADD_ERROR;
        }
        id = from_resume ? resume_id(s, *p, atp) : id_of(atp.ti ? atp.ti->info_hashes() : atp.info_hashes);
    } catch (std::exception const &e) {
        set_err(err, err_len, e.what());
        return RT_ADD_ERROR;
    }

    if (out_id) std::snprintf(out_id, 41, "%s", id.c_str());
    {
        std::lock_guard<std::mutex> lock(s->mu);
        if (s->torrents.count(id)) return RT_ADD_DUPLICATE;
    }

    // A resume file keeps its own save path unless the caller gives one (the iPad's sandbox folder can move).
    bool const moved = from_resume && p->save_path && *p->save_path && atp.save_path != p->save_path;
    if (moved) atp.save_path = p->save_path;
    if (!from_resume) {
        if (p->save_path) atp.save_path = p->save_path;
        switch (p->start_mode) {
        case RT_START_PAUSED:
            atp.flags |= lt::torrent_flags::paused;
            atp.flags &= ~lt::torrent_flags::auto_managed;
            break;
        case RT_START_FORCED:
            atp.flags &= ~(lt::torrent_flags::paused | lt::torrent_flags::auto_managed);
            break;
        default: // queued: auto-managed, libtorrent's queue starts it when a slot is free
            atp.flags |= lt::torrent_flags::paused | lt::torrent_flags::auto_managed;
            break;
        }
        if (p->sequential) atp.flags |= lt::torrent_flags::sequential_download;
        atp.total_uploaded = p->uploaded;
        atp.total_downloaded = p->downloaded;
        if (p->added_time > 0) atp.added_time = static_cast<std::time_t>(p->added_time);
        if (p->completed_time > 0) atp.completed_time = static_cast<std::time_t>(p->completed_time);
        if (p->seeding_seconds > 0) {
            atp.seeding_time = static_cast<int>(p->seeding_seconds);
            atp.finished_time = static_cast<int>(p->seeding_seconds);
        }
        if (p->active_seconds > 0) atp.active_time = static_cast<int>(p->active_seconds);

        if (p->file_priorities && p->file_priorities_count > 0) {
            atp.file_priorities.clear();
            for (int i = 0; i < p->file_priorities_count; ++i) {
                int const v = std::clamp(p->file_priorities[i], 0, 7);
                atp.file_priorities.push_back(lt::download_priority_t(static_cast<std::uint8_t>(v)));
            }
        }
        if (atp.ti && p->file_names && p->file_names_count > 0) {
            auto const &files = atp.ti->files();
            int const n = std::min(p->file_names_count, files.num_files());
            for (int i = 0; i < n; ++i) {
                char const *name = p->file_names[i];
                if (!name || !*name) continue;
                lt::file_index_t const fi(i);
                if (files.file_path(fi) != name) atp.renamed_files[fi] = name;
            }
        }
        if (p->seed_mode_if_complete && atp.ti && all_files_present(*atp.ti, atp.save_path, atp.renamed_files)) {
            atp.flags |= lt::torrent_flags::seed_mode;
            if (used_seed_mode) *used_seed_mode = true;
        }
    }

    rt_session::extras_t extras{atp.comment, atp.created_by, static_cast<std::int64_t>(atp.creation_date)};
    lt::error_code ec;
    lt::torrent_handle h;
    {
        std::lock_guard<std::mutex> lock(s->mu);
        h = s->ses->add_torrent(std::move(atp), ec);
        if (ec) {
            set_err(err, err_len, ec.message());
            return RT_ADD_ERROR;
        }
        // libtorrent can return the existing handle for the other hash of a hybrid torrent.
        auto const [it, inserted] = s->ids.emplace(h, id);
        if (!inserted) {
            if (out_id) std::snprintf(out_id, 41, "%s", it->second.c_str());
            return RT_ADD_DUPLICATE;
        }
        s->torrents[id] = h;
        s->extras[id] = std::move(extras);
    }
    // Overriding add_torrent_params on restore doesn't mark resume data dirty.
    // A paused torrent might never transfer another byte before iOS suspends us.
    if (!from_resume || moved) h.save_resume_data(lt::torrent_handle::save_info_dict);
    return RT_ADD_OK;
}

void rt_session_get_status(rt_session *s, void *ctx, rt_status_cb cb) {
    if (!s || !cb) return;
    auto const statuses = s->ses->get_torrent_status(
        [](lt::torrent_status const &) { return true; },
        lt::torrent_handle::query_name | lt::torrent_handle::query_save_path | lt::torrent_handle::query_torrent_file);
    for (auto const &st : statuses) {
        auto const id = active_id(s, st.handle);
        if (id.empty()) continue;
        std::string const error = st.errc ? st.errc.message() : std::string();
        rt_torrent_status o{};
        o.id = id.c_str();
        o.name = st.name.c_str();
        o.save_path = st.save_path.c_str();
        o.error = error.c_str();
        o.current_tracker = st.current_tracker.c_str();
        o.state = static_cast<int>(st.state);
        o.paused = bool(st.flags & lt::torrent_flags::paused);
        o.auto_managed = bool(st.flags & lt::torrent_flags::auto_managed);
        o.sequential = bool(st.flags & lt::torrent_flags::sequential_download);
        o.seed_mode = bool(st.flags & lt::torrent_flags::seed_mode);
        o.has_metadata = st.has_metadata;
        o.is_seeding = st.is_seeding;
        o.is_finished = st.is_finished;
        o.moving_storage = st.moving_storage;
        o.progress = st.progress;
        o.total_size = st.total;
        o.total_wanted = st.total_wanted;
        o.total_wanted_done = st.total_wanted_done;
        o.total_done = st.total_done;
        o.all_time_upload = st.all_time_upload;
        o.all_time_download = st.all_time_download;
        o.download_rate = st.download_payload_rate;
        o.upload_rate = st.upload_payload_rate;
        o.num_seeds = st.num_seeds;
        o.num_peers = st.num_peers;
        o.list_seeds = st.list_seeds;
        o.list_peers = st.list_peers;
        o.num_complete = st.num_complete;
        o.num_incomplete = st.num_incomplete;
        o.added_time = static_cast<int64_t>(st.added_time);
        o.completed_time = static_cast<int64_t>(st.completed_time);
        o.seeding_seconds = st.seeding_duration.count();
        o.active_seconds = st.active_duration.count();
        auto const ti = st.torrent_file.lock();
        o.num_files = ti ? real_file_count(*ti) : 0;
        o.queue_position = static_cast<int>(st.queue_position);
        o.is_private = ti ? ti->priv() : false;
        cb(ctx, &o);
    }
}

bool rt_torrent_pause(rt_session *s, const char *id) {
    auto h = find(s, id);
    if (!h.is_valid()) return false;
    h.unset_flags(lt::torrent_flags::auto_managed);
    h.pause();
    return true;
}

bool rt_torrent_resume(rt_session *s, const char *id, bool force) {
    auto h = find(s, id);
    if (!h.is_valid()) return false;
    if (force) {
        h.unset_flags(lt::torrent_flags::auto_managed);
        h.resume();
    } else {
        // Hand it to the queue; libtorrent resumes it when a slot is free.
        h.set_flags(lt::torrent_flags::auto_managed);
    }
    return true;
}

bool rt_torrent_queue_move(rt_session *s, const char *id, int op) {
    auto h = find(s, id);
    if (!h.is_valid()) return false;
    switch (op) {
    case RT_QUEUE_UP: h.queue_position_up(); break;
    case RT_QUEUE_DOWN: h.queue_position_down(); break;
    case RT_QUEUE_TOP: h.queue_position_top(); break;
    case RT_QUEUE_BOTTOM: h.queue_position_bottom(); break;
    default: return false;
    }
    return true;
}

bool rt_torrent_recheck(rt_session *s, const char *id) {
    auto h = find(s, id);
    if (!h.is_valid()) return false;
    h.force_recheck();
    return true;
}

bool rt_torrent_reannounce(rt_session *s, const char *id) {
    auto h = find(s, id);
    if (!h.is_valid()) return false;
    h.force_reannounce(0, -1, lt::torrent_handle::ignore_min_interval);
    h.force_dht_announce();
    return true;
}

bool rt_torrent_remove(rt_session *s, const char *id, bool delete_files) {
    if (!s || !id) return false;
    lt::torrent_handle h;
    {
        std::lock_guard<std::mutex> lock(s->mu);
        auto it = s->torrents.find(id);
        if (it == s->torrents.end()) return false;
        h = it->second;
        s->torrents.erase(it);
        s->extras.erase(id);
        s->ses->remove_torrent(h, delete_files ? lt::session::delete_files : lt::remove_flags_t{});
        std::error_code ec;
        fs::remove(resume_path(s, id), ec);
    }
    return true;
}

bool rt_torrent_set_sequential(rt_session *s, const char *id, bool on) {
    auto h = find(s, id);
    if (!h.is_valid()) return false;
    if (on) h.set_flags(lt::torrent_flags::sequential_download);
    else h.unset_flags(lt::torrent_flags::sequential_download);
    return true;
}

bool rt_torrent_reset_save_path(rt_session *s, const char *id, const char *path) {
    auto h = find(s, id);
    if (!h.is_valid() || !path) return false;
    // Only record the new location; nothing is moved or checked (the files are already there, e.g. after
    // iPadOS gave the app a new sandbox path).
    h.move_storage(path, lt::move_flags_t::reset_save_path_unchecked);
    return true;
}

bool rt_torrent_move_storage(rt_session *s, const char *id, const char *path) {
    auto h = find(s, id);
    if (!h.is_valid() || !path) return false;
    h.move_storage(path, lt::move_flags_t::dont_replace);
    return true;
}

bool rt_torrent_set_limits(rt_session *s, const char *id, int download_bps, int upload_bps) {
    auto h = find(s, id);
    if (!h.is_valid()) return false;
    h.set_download_limit(download_bps > 0 ? download_bps : -1);
    h.set_upload_limit(upload_bps > 0 ? upload_bps : -1);
    return true;
}

bool rt_torrent_set_peer_limits(rt_session *s, const char *id, int max_connections, int max_uploads) {
    auto h = find(s, id);
    if (!h.is_valid()) return false;
    h.set_max_connections(max_connections > 0 ? max_connections : 0xffffff);
    h.set_max_uploads(max_uploads > 0 ? max_uploads : 0xffffff);
    return true;
}

bool rt_torrent_set_file_priority(rt_session *s, const char *id, int file_index, int priority) {
    auto h = find(s, id);
    if (!h.is_valid() || file_index < 0) return false;
    h.file_priority(lt::file_index_t(file_index),
                    lt::download_priority_t(static_cast<std::uint8_t>(std::clamp(priority, 0, 7))));
    return true;
}

bool rt_torrent_connect_peer(rt_session *s, const char *id, const char *ip, int port) {
    auto h = find(s, id);
    if (!h.is_valid() || !ip) return false;
    lt::error_code ec;
    auto const addr = lt::make_address(ip, ec);
    if (ec) return false;
    // Submitted as a tracker-sourced peer: libtorrent gives up on a peer after max_failcount failed connects
    // and only lowers that count when a tracker reports the peer again, so a manual re-add (or Riptide's retry)
    // of a peer that was down for a while would otherwise never connect again.
    h.connect_peer(lt::tcp::endpoint(addr, static_cast<std::uint16_t>(port)), lt::peer_info::tracker);
    return true;
}

bool rt_torrent_get_files(rt_session *s, const char *id, void *ctx, rt_file_cb cb) {
    auto h = find(s, id);
    if (!h.is_valid() || !cb) return false;
    auto const ti = h.torrent_file();
    if (!ti) return true;
    std::vector<std::int64_t> progress;
    h.file_progress(progress, lt::torrent_handle::piece_granularity);
    auto const prios = h.get_file_priorities();
    auto const &files = ti->files();
    for (auto const i : files.file_range()) {
        if (files.pad_file_at(i)) continue;
        int const idx = static_cast<int>(i);
        std::string const path = files.file_path(i);
        rt_file_entry e{};
        e.index = idx;
        e.path = path.c_str();
        e.size = files.file_size(i);
        e.downloaded = idx < static_cast<int>(progress.size()) ? progress[static_cast<size_t>(idx)] : 0;
        e.priority = idx < static_cast<int>(prios.size())
                         ? static_cast<int>(static_cast<std::uint8_t>(prios[static_cast<size_t>(idx)]))
                         : 4;
        cb(ctx, &e);
    }
    return true;
}

bool rt_torrent_get_trackers(rt_session *s, const char *id, void *ctx, rt_tracker_cb cb) {
    auto h = find(s, id);
    if (!h.is_valid() || !cb) return false;
    for (auto const &ae : h.trackers()) {
        bool updating = false, working = false, failed = false;
        std::string message, endpoints;
        int seeds = -1, peers = -1, downloaded = -1;
        for (auto const &ep : ae.endpoints) {
            // Per listen socket: worst/best state across the v1/v2 info-hashes actually in use.
            int ep_status = RT_TRACKER_NOT_CONTACTED;
            std::string ep_message;
            for (auto const &ih : ep.info_hashes) {
                // `message` is the tracker's own text (its "failure reason" or warning); `last_error`
                // is libtorrent's generic code ("tracker sent a failure message"). Prefer the former.
                std::string const err = ih.last_error ? ih.last_error.message() : std::string();
                std::string const msg = !ih.message.empty() ? ih.message : err;
                bool const skipped = !ep.enabled || msg.find("unreachable") != std::string::npos
                                     || err.find("unreachable") != std::string::npos;
                if (ih.updating) ep_status = RT_TRACKER_UPDATING;
                else if (skipped && ep_status == RT_TRACKER_NOT_CONTACTED) ep_status = RT_TRACKER_SKIPPED;
                else if (ih.fails > 0 && !skipped && ep_status != RT_TRACKER_WORKING) ep_status = RT_TRACKER_ERROR;
                else if (ih.fails == 0 && ih.start_sent) ep_status = RT_TRACKER_WORKING;
                if (ep_message.empty() && !msg.empty()) ep_message = msg;
                seeds = std::max(seeds, ih.scrape_complete);
                peers = std::max(peers, ih.scrape_incomplete);
                downloaded = std::max(downloaded, ih.scrape_downloaded);
            }
            if (ep_status == RT_TRACKER_UPDATING) updating = true;
            if (ep_status == RT_TRACKER_WORKING) working = true;
            if (ep_status == RT_TRACKER_ERROR) {
                failed = true;
                if (message.empty()) message = ep_message;
            }
            endpoints += addr_string(ep.local_endpoint.address()) + "\t" + std::to_string(ep_status) + "\t" + ep_message + "\n";
        }
        rt_tracker_entry t{};
        t.url = ae.url.c_str();
        t.tier = ae.tier;
        // Working on any socket counts as working; errors only matter when nothing works.
        t.status = working    ? RT_TRACKER_WORKING
                   : updating ? RT_TRACKER_UPDATING
                   : failed   ? RT_TRACKER_ERROR
                              : RT_TRACKER_NOT_CONTACTED;
        std::string const shown = t.status == RT_TRACKER_ERROR ? message : std::string();
        t.message = shown.c_str();
        t.seeds = seeds;
        t.peers = peers;
        t.downloaded = downloaded;
        t.endpoints = endpoints.c_str();
        cb(ctx, &t);
    }
    return true;
}

bool rt_torrent_get_peers(rt_session *s, const char *id, void *ctx, rt_peer_cb cb) {
    auto h = find(s, id);
    if (!h.is_valid() || !cb) return false;
    std::vector<lt::peer_info> peers;
    h.get_peer_info(peers);
    for (auto const &pi : peers) {
        std::string const ip = addr_string(pi.ip.address());
        rt_peer_entry e{};
        e.ip = ip.c_str();
        e.port = pi.ip.port();
        e.client = pi.client.c_str();
        e.progress = pi.progress;
        e.download_rate = pi.payload_down_speed;  // payload, like torrent rates (protocol chatter excluded)
        e.upload_rate = pi.payload_up_speed;
        e.total_download = pi.total_download;
        e.total_upload = pi.total_upload;
        e.is_seed = bool(pi.flags & lt::peer_info::seed);
        e.is_utp = bool(pi.flags & lt::peer_info::utp_socket);
        e.is_encrypted = bool(pi.flags & (lt::peer_info::rc4_encrypted | lt::peer_info::plaintext_encrypted));
        e.is_incoming = !(pi.flags & lt::peer_info::local_connection);
        cb(ctx, &e);
    }
    return true;
}

/* ===== Events ===== */

void rt_session_poll_events(rt_session *s, void *ctx, rt_event_cb cb) {
    if (!s) return;
    std::vector<lt::alert *> alerts;
    s->ses->pop_alerts(&alerts);
    for (lt::alert *a : alerts) {
        if (auto const *r = lt::alert_cast<lt::save_resume_data_alert>(a)) {
            write_resume(s, r);
            continue;
        }
        if (!cb) continue;

        rt_event ev{};
        std::string id, message, address;
        auto const torrent_id = [s](lt::torrent_alert const *t) { return active_id(s, t->handle); };

        if (auto const *t = lt::alert_cast<lt::torrent_finished_alert>(a)) {
            ev.type = RT_EVENT_TORRENT_FINISHED;
            id = torrent_id(t);
            if (id.empty()) continue;
            t->handle.save_resume_data(lt::torrent_handle::save_info_dict);
        } else if (auto const *t = lt::alert_cast<lt::metadata_received_alert>(a)) {
            ev.type = RT_EVENT_METADATA_RECEIVED;
            id = torrent_id(t);
            if (id.empty()) continue;
            t->handle.save_resume_data(lt::torrent_handle::save_info_dict);
        } else if (auto const *t = lt::alert_cast<lt::torrent_removed_alert>(a)) {
            ev.type = RT_EVENT_TORRENT_REMOVED;
            std::lock_guard<std::mutex> lock(s->mu);
            auto const it = s->ids.find(t->handle);
            if (it == s->ids.end()) continue;
            id = it->second;
            s->ids.erase(it);
            if (s->torrents.count(id)) continue; // already re-added
        } else if (auto const *t = lt::alert_cast<lt::torrent_error_alert>(a)) {
            ev.type = RT_EVENT_TORRENT_ERROR;
            id = torrent_id(t);
            if (id.empty()) continue;
            message = t->error.message();
            ev.error_code = t->error.value();
        } else if (auto const *t = lt::alert_cast<lt::file_error_alert>(a)) {
            ev.type = RT_EVENT_FILE_ERROR;
            id = torrent_id(t);
            if (id.empty()) continue;
            message = std::string(t->filename()) + ": " + t->error.message();
            ev.error_code = t->error.value();
        } else if (auto const *t = lt::alert_cast<lt::tracker_error_alert>(a)) {
            ev.type = RT_EVENT_TRACKER_ERROR;
            id = torrent_id(t);
            if (id.empty()) continue;
            std::string const reason = t->failure_reason();
            message = reason.empty() ? t->error.message() : reason;
            address = t->tracker_url();
            ev.error_code = t->error.value();
        } else if (auto const *t = lt::alert_cast<lt::tracker_reply_alert>(a)) {
            ev.type = RT_EVENT_TRACKER_REPLY;
            id = torrent_id(t);
            if (id.empty()) continue;
            message = t->tracker_url();
        } else if (auto const *t = lt::alert_cast<lt::listen_succeeded_alert>(a)) {
            ev.type = RT_EVENT_LISTEN_SUCCEEDED;
            address = addr_string(t->address);
            ev.port = t->port;
            ev.socket_type = socket_kind(t->socket_type);
        } else if (auto const *t = lt::alert_cast<lt::listen_failed_alert>(a)) {
            ev.type = RT_EVENT_LISTEN_FAILED;
            address = addr_string(t->address);
            ev.port = t->port;
            ev.socket_type = socket_kind(t->socket_type);
            ev.error_code = t->error.value();
            message = t->error.message();
        } else if (auto const *t = lt::alert_cast<lt::portmap_alert>(a)) {
            ev.type = RT_EVENT_PORTMAP_SUCCEEDED;
            ev.external_port = t->external_port;
            ev.socket_type = t->map_transport == lt::portmap_transport::upnp ? RT_PORTMAP_UPNP : RT_PORTMAP_NATPMP;
            ev.protocol = t->map_protocol == lt::portmap_protocol::tcp   ? RT_PROTO_TCP
                          : t->map_protocol == lt::portmap_protocol::udp ? RT_PROTO_UDP
                                                                         : RT_PROTO_NONE;
            address = addr_string(t->local_address);
            message = t->message();
        } else if (auto const *t = lt::alert_cast<lt::portmap_error_alert>(a)) {
            ev.type = RT_EVENT_PORTMAP_FAILED;
            ev.socket_type = t->map_transport == lt::portmap_transport::upnp ? RT_PORTMAP_UPNP : RT_PORTMAP_NATPMP;
            ev.error_code = t->error.value();
            address = addr_string(t->local_address);
            message = t->error.message();
        } else if (auto const *t = lt::alert_cast<lt::external_ip_alert>(a)) {
            ev.type = RT_EVENT_EXTERNAL_IP;
            address = addr_string(t->external_address);
        } else if (auto const *t = lt::alert_cast<lt::storage_moved_alert>(a)) {
            ev.type = RT_EVENT_STORAGE_MOVED;
            id = torrent_id(t);
            if (id.empty()) continue;
            message = t->storage_path();
            t->handle.save_resume_data(lt::torrent_handle::save_info_dict);
        } else if (auto const *t = lt::alert_cast<lt::storage_moved_failed_alert>(a)) {
            ev.type = RT_EVENT_STORAGE_MOVE_FAILED;
            id = torrent_id(t);
            if (id.empty()) continue;
            message = t->error.message();
        } else if (auto const *t = lt::alert_cast<lt::session_stats_alert>(a)) {
            ev.type = RT_EVENT_SESSION_STATS;
            auto const counters = t->counters();
            auto const metric = [&](int idx) -> int64_t {
                return idx >= 0 && idx < static_cast<int>(counters.size()) ? counters[idx] : 0;
            };
            ev.value = metric(s->dht_nodes_idx);
            ev.sent_payload = metric(s->sent_payload_idx);
            ev.recv_payload = metric(s->recv_payload_idx);
            ev.sent_total = metric(s->sent_idx);
            ev.recv_total = metric(s->recv_idx);
            ev.peers_connected = metric(s->peers_idx);
        } else {
            continue;
        }
        ev.id = id.c_str();
        ev.message = message.c_str();
        ev.address = address.c_str();
        cb(ctx, &ev);
    }
}

/* ===== .torrent files ===== */

bool rt_read_torrent_info(const char *path, void *ctx, rt_info_cb cb, char *err, size_t err_len) {
    try {
        auto const atp = lt::load_torrent_file(path);
        if (!atp.ti) {
            set_err(err, err_len, "no metadata in torrent file");
            return false;
        }
        std::string const id = id_of(atp.ti->info_hashes());
        std::string const name = atp.ti->name();
        // libtorrent 2.1 parses comment/creator into add_torrent_params, not torrent_info.
        std::string const comment = !atp.comment.empty() ? atp.comment : atp.ti->comment();
        rt_torrent_info info{};
        info.id = id.c_str();
        info.name = name.c_str();
        info.total_size = atp.ti->total_size();
        info.num_files = real_file_count(*atp.ti);
        info.is_private = atp.ti->priv();
        info.comment = comment.c_str();
        if (cb) cb(ctx, &info);
        return true;
    } catch (std::exception const &e) {
        set_err(err, err_len, e.what());
        return false;
    }
}

bool rt_read_torrent_files(const char *path, void *ctx, rt_info_file_cb cb, char *err, size_t err_len) {
    try {
        auto const atp = lt::load_torrent_file(path);
        if (!atp.ti) {
            set_err(err, err_len, "no metadata in torrent file");
            return false;
        }
        auto const &files = atp.ti->files();
        for (auto const i : files.file_range()) {
            std::string const p = files.file_path(i);
            if (cb) cb(ctx, static_cast<int>(i), p.c_str(), files.pad_file_at(i) ? -1 : files.file_size(i));
        }
        return true;
    } catch (std::exception const &e) {
        set_err(err, err_len, e.what());
        return false;
    }
}

bool rt_create_torrent(const char *source_path, const char *output_path, const char *tracker_url, int piece_size,
                       bool is_private, char *err, size_t err_len) {
    try {
        fs::path const src = fs::absolute(source_path);
        lt::create_torrent t(lt::list_files(src.string()), piece_size);
        if (tracker_url && *tracker_url) t.add_tracker(tracker_url);
        t.set_priv(is_private);
        t.set_creator("Riptide");
        lt::set_piece_hashes(t, src.parent_path().string());
        if (!write_file_atomic(output_path, t.generate_buf())) {
            set_err(err, err_len, std::string("can't write ") + output_path);
            return false;
        }
        return true;
    } catch (std::exception const &e) {
        set_err(err, err_len, e.what());
        return false;
    }
}

/* ===== More torrent operations ===== */

bool rt_torrent_magnet_uri(rt_session *s, const char *id, void *ctx, rt_string_cb cb) {
    auto h = find(s, id);
    if (!h.is_valid() || !cb) return false;
    std::string const uri = lt::make_magnet_uri(h);
    if (uri.empty()) return false;
    cb(ctx, uri.c_str());
    return true;
}

bool rt_torrent_save_torrent_file(rt_session *s, const char *id, const char *path, char *err, size_t err_len) {
    auto h = find(s, id);
    if (!h.is_valid() || !path) {
        set_err(err, err_len, "unknown torrent");
        return false;
    }
    try {
        auto ti = h.torrent_file_with_hashes();
        if (!ti) {
            set_err(err, err_len, h.torrent_file() ? "the torrent's v2 piece hashes aren't complete yet"
                                                   : "the torrent's metadata hasn't been downloaded yet");
            return false;
        }
        // Written by hand rather than with write_torrent_file(): that takes v2 piece layers from
        // add_torrent_params::merkle_trees, not from the torrent_info, so every v2/hybrid torrent failed with
        // "missing piece layer hashes". The info section is copied byte for byte (same info-hash, private
        // flag and source tag).
        lt::entry e;
        auto const info = ti->info_section();
        e["info"] = lt::entry::preformatted_type(info.begin(), info.end());
        if (ti->v2()) {
            auto const &fs = ti->layout();
            auto &layers = e["piece layers"].dict();
            for (lt::file_index_t f : fs.file_range()) {
                if (fs.pad_file_at(f) || fs.file_size(f) <= fs.piece_length()) continue;
                auto const layer = ti->piece_layer(f);
                if (layer.empty()) {
                    set_err(err, err_len, "the torrent's v2 piece hashes aren't complete yet");
                    return false;
                }
                layers[fs.root(f).to_string()] = std::string(layer.begin(), layer.end());
            }
        }
        std::vector<std::vector<std::string>> tiers;
        for (auto const &ae : h.trackers()) {
            if (tiers.size() <= ae.tier) tiers.resize(ae.tier + 1);
            tiers[ae.tier].push_back(ae.url);
        }
        tiers.erase(std::remove_if(tiers.begin(), tiers.end(), [](auto const &t) { return t.empty(); }), tiers.end());
        if (!tiers.empty()) {
            e["announce"] = tiers.front().front();
            auto &list = e["announce-list"].list();
            for (auto const &tier : tiers) {
                lt::entry::list_type urls;
                for (auto const &u : tier) urls.emplace_back(u);
                list.emplace_back(std::move(urls));
            }
        }
        auto &seeds = e["url-list"].list();
        for (auto const &ws : ti->web_seeds()) seeds.emplace_back(ws.url);
        if (seeds.empty()) e.dict().erase("url-list");
        // libtorrent 2.x keeps comment / creator / date outside torrent_info: use what the add recorded.
        std::string comment = ti->comment(), creator = ti->creator();
        std::int64_t created = ti->creation_date();
        {
            std::lock_guard<std::mutex> lock(s->mu);
            auto const it = s->extras.find(id);
            if (it != s->extras.end()) {
                if (comment.empty()) comment = it->second.comment;
                if (creator.empty()) creator = it->second.created_by;
                if (created <= 0) created = it->second.creation_date;
            }
        }
        if (!comment.empty()) e["comment"] = comment;
        if (!creator.empty()) e["created by"] = creator;
        if (created > 0) e["creation date"] = created;
        std::vector<char> buf;
        lt::bencode(std::back_inserter(buf), e);
        if (!write_file_atomic(path, buf)) {
            set_err(err, err_len, std::string("can't write ") + path);
            return false;
        }
        return true;
    } catch (std::exception const &e) {
        set_err(err, err_len, e.what());
        return false;
    }
}

bool rt_torrent_replace_trackers(rt_session *s, const char *id, const char *const *urls, const int *tiers, int count) {
    auto h = find(s, id);
    if (!h.is_valid() || count < 0) return false;
    std::vector<lt::announce_entry> list;
    for (int i = 0; i < count; ++i) {
        if (!urls[i] || !*urls[i]) continue;
        lt::announce_entry ae(urls[i]);
        ae.tier = static_cast<std::uint8_t>(tiers ? std::clamp(tiers[i], 0, 255) : 0);
        list.push_back(std::move(ae));
    }
    h.replace_trackers(list);
    if (!list.empty()) h.force_reannounce(0, -1, lt::torrent_handle::ignore_min_interval);
    return true;
}

int rt_session_set_ip_filter(rt_session *s, const char *const *firsts, const char *const *lasts, int count) {
    if (!s) return 0;
    lt::ip_filter filter;
    int applied = 0;
    for (int i = 0; i < count; ++i) {
        if (!firsts[i] || !lasts[i]) continue;
        lt::error_code e1, e2;
        auto a = lt::make_address(firsts[i], e1);
        auto b = lt::make_address(lasts[i], e2);
        if (e1 || e2 || a.is_v4() != b.is_v4()) continue;
        if (b < a) std::swap(a, b);
        try {
            filter.add_rule(a, b, lt::ip_filter::blocked);
            ++applied;
        } catch (...) {
        }
    }
    s->ses->set_ip_filter(std::move(filter));
    return applied;
}

int rt_session_set_local_networks(rt_session *s, const char *const *firsts, const char *const *lasts, int count) {
    if (!s) return 0;
    int applied = 0;
    lt::ip_filter filter = peer_class_filter(firsts, lasts, count, &applied);
    s->ses->set_peer_class_filter(filter);
    std::lock_guard<std::mutex> lock(s->lan->mu);
    s->lan->classes = std::move(filter);
    return applied;
}

void rt_session_set_lan_client_name(rt_session *s, const char *name) {
    if (!s) return;
    std::lock_guard<std::mutex> lock(s->lan->mu);
    s->lan->name = name ? name : "";
}

bool rt_create_torrent_ex(const rt_create_params *p, void *ctx, rt_progress_cb progress, char *out_id, char *err,
                          size_t err_len) {
    if (!p || !p->source_path || !p->output_path) {
        set_err(err, err_len, "missing source or output path");
        return false;
    }
    try {
        fs::path const src = fs::absolute(p->source_path);
        lt::create_flags_t flags{};
        if (p->format == RT_CREATE_V1) flags |= lt::create_torrent::v1_only;
        if (p->format == RT_CREATE_V2) flags |= lt::create_torrent::v2_only;
        std::string const root = src.string();
        bool const skip_hidden = p->skip_hidden;
        // The predicate sees every file and folder (a rejected folder isn't descended into). Never reject
        // the chosen root itself, even if its own name starts with a dot.
        auto const keep = [&](std::string const &path) {
            if (!skip_hidden || path == root) return true;
            std::string const name = fs::path(path).filename().string();
            return name.empty() || name[0] != '.';
        };
        lt::create_torrent t(lt::list_files(root, keep, flags), p->piece_size, flags);
        for (int i = 0; i < p->tracker_count; ++i)
            if (p->trackers[i] && *p->trackers[i]) t.add_tracker(p->trackers[i], p->tracker_tiers ? p->tracker_tiers[i] : i);
        for (int i = 0; i < p->web_seed_count; ++i)
            if (p->web_seeds[i] && *p->web_seeds[i]) t.add_url_seed(p->web_seeds[i]);
        if (p->comment && *p->comment) t.set_comment(p->comment);
        t.set_creator(p->creator && *p->creator ? p->creator : "Riptide");
        t.set_priv(p->is_private);
        int const total = t.num_pieces();
        lt::error_code ec;
        lt::set_piece_hashes(t, src.parent_path().string(), [&](lt::piece_index_t const i) {
            if (progress) progress(ctx, static_cast<int>(i) + 1, total);
        }, ec);
        if (ec) {
            set_err(err, err_len, ec.message());
            return false;
        }
        lt::entry e = t.generate();
        // Private trackers use a "source" key so the same content gets a different info-hash per tracker.
        if (p->source_tag && *p->source_tag) e["info"]["source"] = p->source_tag;
        std::vector<char> buf;
        lt::bencode(std::back_inserter(buf), e);
        if (!write_file_atomic(p->output_path, buf)) {
            set_err(err, err_len, std::string("can't write ") + p->output_path);
            return false;
        }
        if (out_id) {
            lt::torrent_info const ti(lt::span<char const>(buf.data(), static_cast<std::ptrdiff_t>(buf.size())),
                                      lt::from_span);
            std::snprintf(out_id, 41, "%s", id_of(ti.info_hashes()).c_str());
        }
        return true;
    } catch (std::exception const &e) {
        set_err(err, err_len, e.what());
        return false;
    }
}

} // extern "C"
