// C API over libtorrent-rasterbar, consumed by Swift (TorrentKit).
// Every string handed to a callback is only valid for the duration of that callback.
#ifndef RIPTIDE_BRIDGE_H
#define RIPTIDE_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* ===== Settings (libtorrent settings_pack, addressed by setting name) ===== */

typedef struct rt_settings rt_settings;

rt_settings *rt_settings_create(void);
void rt_settings_destroy(rt_settings *p);
/* Parses value according to the setting's type ("true"/"false" for bools).
   Returns false for an unknown name or an unparsable value. */
bool rt_settings_set(rt_settings *p, const char *name, const char *value);

/* ===== Session ===== */

typedef struct rt_session rt_session;

/* state_dir holds resume data (resume/<id>.fastresume) and DHT state (session.state).
   Returns NULL and fills err on failure. */
rt_session *rt_session_create(const char *state_dir, const rt_settings *settings, char *err, size_t err_len);
/* Saves resume data for every torrent plus DHT state, then shuts the session down. Blocks. */
void rt_session_destroy(rt_session *s);
void rt_session_apply_settings(rt_session *s, const rt_settings *p);
/* Closes and reopens every listen socket and re-requests router port mappings. */
void rt_session_reopen_sockets(rt_session *s);
int rt_session_listen_port(rt_session *s);
bool rt_session_is_listening(rt_session *s);
/* Asks for a SESSION_STATS event (DHT node count) on the next poll. */
void rt_session_request_stats(rt_session *s);
/* Asks every torrent to write resume data; files are written while polling events. */
void rt_session_save_resume_data(rt_session *s, bool only_if_modified);
const char *rt_libtorrent_version(void);

/* ===== Torrents ===== */

typedef struct {
    const char *torrent_file;        /* path to a .torrent file, or NULL */
    const char *magnet_uri;          /* magnet link, or NULL */
    const char *resume_file;         /* .fastresume written by this bridge; other fields are ignored */
    bool restoring_library;          /* first pass: prefer saved metadata over legacy magnet stubs */
    const char *save_path;
    int start_mode;                  /* RT_START_* */
    bool sequential;
    bool seed_mode_if_complete;      /* skip the hash check when every file exists with the right size */
    int64_t uploaded;                /* historic totals carried over from another client */
    int64_t downloaded;
    int64_t added_time;              /* unix time; 0 = now */
    int64_t completed_time;
    int64_t seeding_seconds;
    int64_t active_seconds;
    const int *file_priorities;      /* 0 = don't download, 1..7; NULL = all normal */
    int file_priorities_count;
    const char *const *file_names;   /* on-disk relative path per file index (renamed files); NULL entries = unchanged */
    int file_names_count;
} rt_add_params;

enum { RT_ADD_OK = 0, RT_ADD_DUPLICATE = 1, RT_ADD_DEFERRED = 2, RT_ADD_ERROR = -1 };
/* QUEUED: started, but the queue decides when it is active. PAUSED: stopped by the user.
   FORCED: active regardless of queue limits. */
enum { RT_START_QUEUED = 0, RT_START_PAUSED = 1, RT_START_FORCED = 2 };

/* out_id must hold at least 41 bytes (40 hex chars + NUL). */
int rt_session_add_torrent(rt_session *s, const rt_add_params *p, char *out_id, bool *used_seed_mode, char *err, size_t err_len);

enum {
    RT_STATE_CHECKING_FILES = 1,
    RT_STATE_DOWNLOADING_METADATA = 2,
    RT_STATE_DOWNLOADING = 3,
    RT_STATE_FINISHED = 4,
    RT_STATE_SEEDING = 5,
    RT_STATE_CHECKING_RESUME = 7
};

typedef struct {
    const char *id;
    const char *name;
    const char *save_path;
    const char *error;               /* "" when there is no error */
    const char *current_tracker;
    int state;                       /* RT_STATE_* */
    bool paused;
    bool auto_managed;               /* paused && auto_managed == waiting in queue */
    bool sequential;
    bool has_metadata;
    bool is_seeding;
    bool is_finished;
    bool moving_storage;
    bool seed_mode;
    float progress;
    int64_t total_size;
    int64_t total_wanted;
    int64_t total_wanted_done;
    int64_t total_done;
    int64_t all_time_upload;
    int64_t all_time_download;
    int download_rate;               /* payload bytes/s */
    int upload_rate;
    int num_seeds;                   /* connected */
    int num_peers;
    int list_seeds;                  /* known in swarm */
    int list_peers;
    int num_complete;                /* from tracker scrape, -1 = unknown */
    int num_incomplete;
    int64_t added_time;
    int64_t completed_time;
    int64_t seeding_seconds;
    int64_t active_seconds;
    int num_files;
    int queue_position;              /* -1 when not queued (seeding / not auto-managed) */
    bool is_private;                 /* the torrent's private flag (false while metadata is unknown) */
} rt_torrent_status;

typedef void (*rt_status_cb)(void *ctx, const rt_torrent_status *st);
void rt_session_get_status(rt_session *s, void *ctx, rt_status_cb cb);

bool rt_torrent_pause(rt_session *s, const char *id);
/* force = bypass the queue (Force Start). */
bool rt_torrent_resume(rt_session *s, const char *id, bool force);
enum { RT_QUEUE_UP = 0, RT_QUEUE_DOWN = 1, RT_QUEUE_TOP = 2, RT_QUEUE_BOTTOM = 3 };
bool rt_torrent_queue_move(rt_session *s, const char *id, int op);
bool rt_torrent_recheck(rt_session *s, const char *id);
bool rt_torrent_reannounce(rt_session *s, const char *id);
bool rt_torrent_remove(rt_session *s, const char *id, bool delete_files);
bool rt_torrent_set_sequential(rt_session *s, const char *id, bool on);
/// Records a new save path without moving or checking files (the files already live there).
bool rt_torrent_reset_save_path(rt_session *s, const char *id, const char *path);
bool rt_torrent_move_storage(rt_session *s, const char *id, const char *path);
bool rt_torrent_set_limits(rt_session *s, const char *id, int download_bps, int upload_bps);
/* -1 = unlimited. */
bool rt_torrent_set_peer_limits(rt_session *s, const char *id, int max_connections, int max_uploads);
bool rt_torrent_set_file_priority(rt_session *s, const char *id, int file_index, int priority);
bool rt_torrent_connect_peer(rt_session *s, const char *id, const char *ip, int port);

typedef struct {
    int index;
    const char *path;
    int64_t size;
    int64_t downloaded;
    int priority;
} rt_file_entry;
typedef void (*rt_file_cb)(void *ctx, const rt_file_entry *f);
bool rt_torrent_get_files(rt_session *s, const char *id, void *ctx, rt_file_cb cb);

enum { RT_TRACKER_NOT_CONTACTED = 0, RT_TRACKER_WORKING = 1, RT_TRACKER_UPDATING = 2, RT_TRACKER_ERROR = 3 };
typedef struct {
    const char *url;
    int tier;
    int status;                      /* RT_TRACKER_* */
    const char *message;
    int seeds;
    int peers;
    int downloaded;
    /* One line per local endpoint (listen socket) libtorrent announces from:
       "<local address>\t<RT_TRACKER_* or RT_TRACKER_SKIPPED>\t<message>\n" */
    const char *endpoints;
} rt_tracker_entry;
enum { RT_TRACKER_SKIPPED = 4 };
typedef void (*rt_tracker_cb)(void *ctx, const rt_tracker_entry *t);
bool rt_torrent_get_trackers(rt_session *s, const char *id, void *ctx, rt_tracker_cb cb);

typedef struct {
    const char *ip;
    int port;
    const char *client;
    float progress;
    int download_rate;
    int upload_rate;
    int64_t total_download;
    int64_t total_upload;
    bool is_seed;
    bool is_utp;
    bool is_encrypted;
    bool is_incoming;
} rt_peer_entry;
typedef void (*rt_peer_cb)(void *ctx, const rt_peer_entry *p);
bool rt_torrent_get_peers(rt_session *s, const char *id, void *ctx, rt_peer_cb cb);

/* ===== Events (libtorrent alerts, translated) ===== */

enum {
    RT_EVENT_TORRENT_FINISHED = 1,
    RT_EVENT_TORRENT_REMOVED = 2,
    RT_EVENT_METADATA_RECEIVED = 3,
    RT_EVENT_TORRENT_ERROR = 4,
    RT_EVENT_FILE_ERROR = 5,
    RT_EVENT_TRACKER_ERROR = 6,
    RT_EVENT_LISTEN_SUCCEEDED = 7,
    RT_EVENT_LISTEN_FAILED = 8,
    RT_EVENT_PORTMAP_SUCCEEDED = 9,
    RT_EVENT_PORTMAP_FAILED = 10,
    RT_EVENT_EXTERNAL_IP = 11,
    RT_EVENT_STORAGE_MOVED = 12,
    RT_EVENT_STORAGE_MOVE_FAILED = 13,
    RT_EVENT_SESSION_STATS = 14,
    RT_EVENT_TRACKER_REPLY = 15      /* an announce succeeded (clears a tracker error) */
};
enum { RT_SOCKET_TCP = 0, RT_SOCKET_UTP = 1, RT_SOCKET_OTHER = 2 };
enum { RT_PORTMAP_NATPMP = 0, RT_PORTMAP_UPNP = 1 };
enum { RT_PROTO_NONE = 0, RT_PROTO_TCP = 1, RT_PROTO_UDP = 2 };

typedef struct {
    int type;                        /* RT_EVENT_* */
    const char *id;                  /* torrent id, or "" */
    const char *message;
    const char *address;             /* listen / local / external address, tracker URL, or "" */
    int port;
    int socket_type;                 /* listen events: RT_SOCKET_*; portmap events: RT_PORTMAP_* */
    int protocol;                    /* portmap events: RT_PROTO_* */
    int external_port;               /* portmap events */
    int error_code;                  /* errno-style value, 0 when none */
    int64_t value;                   /* SESSION_STATS: DHT node count */
    /* SESSION_STATS only: cumulative since the session started. */
    int64_t sent_payload;
    int64_t recv_payload;
    int64_t sent_total;              /* including protocol overhead */
    int64_t recv_total;
    int64_t peers_connected;
} rt_event;
typedef void (*rt_event_cb)(void *ctx, const rt_event *ev);
/* Drains pending alerts. Also writes resume data files as they arrive. */
void rt_session_poll_events(rt_session *s, void *ctx, rt_event_cb cb);

/* ===== .torrent files ===== */

typedef struct {
    const char *id;
    const char *name;
    int64_t total_size;
    int num_files;
    bool is_private;
    const char *comment;
} rt_torrent_info;
typedef void (*rt_info_cb)(void *ctx, const rt_torrent_info *info);
bool rt_read_torrent_info(const char *path, void *ctx, rt_info_cb cb, char *err, size_t err_len);
typedef void (*rt_info_file_cb)(void *ctx, int index, const char *path, int64_t size);
bool rt_read_torrent_files(const char *path, void *ctx, rt_info_file_cb cb, char *err, size_t err_len);
bool rt_create_torrent(const char *source_path, const char *output_path, const char *tracker_url,
                       int piece_size, bool is_private, char *err, size_t err_len);

/* ===== More torrent operations ===== */

typedef void (*rt_string_cb)(void *ctx, const char *s);
/* Magnet link for a torrent (works before metadata is known too). */
bool rt_torrent_magnet_uri(rt_session *s, const char *id, void *ctx, rt_string_cb cb);
/* Writes the torrent's metadata (with its current trackers) as a .torrent file.
   Fails while metadata isn't known yet. */
bool rt_torrent_save_torrent_file(rt_session *s, const char *id, const char *path, char *err, size_t err_len);
/* Replaces the tracker list (tiers may be NULL: all tier 0) and re-announces. */
bool rt_torrent_replace_trackers(rt_session *s, const char *id, const char *const *urls, const int *tiers, int count);
/* Session-wide IP filter: blocks every [first, last] range (IPv4 or IPv6 literals) and replaces the
   previous filter. Invalid ranges are skipped; returns how many were applied. count 0 clears it. */
int rt_session_set_ip_filter(rt_session *s, const char *const *firsts, const char *const *lasts, int count);
/// Peers in these address ranges join libtorrent's local peer class (never reached by global rate limits),
/// on top of libtorrent's defaults (private, link-local, loopback). Returns the ranges applied.
int rt_session_set_local_networks(rt_session *s, const char *const *firsts, const char *const *lasts, int count);
/* Client name sent to peers on the local network (the same ranges as above) in the extension handshake, instead
   of user_agent. NULL or "" = everyone sees user_agent. Applies to connections made from now on. */
void rt_session_set_lan_client_name(rt_session *s, const char *name);

enum { RT_CREATE_HYBRID = 0, RT_CREATE_V1 = 1, RT_CREATE_V2 = 2 };
typedef struct {
    const char *source_path;          /* file or folder */
    const char *output_path;          /* .torrent to write */
    const char *const *trackers;
    const int *tracker_tiers;         /* may be NULL */
    int tracker_count;
    const char *const *web_seeds;
    int web_seed_count;
    const char *comment;              /* may be NULL */
    const char *creator;              /* may be NULL */
    const char *source_tag;           /* "source" in the info dict (private trackers); may be NULL */
    int piece_size;                   /* 0 = automatic */
    bool is_private;
    int format;                       /* RT_CREATE_* */
    bool skip_hidden;                 /* leave out files/folders whose name starts with "." (.DS_Store…) */
} rt_create_params;
typedef void (*rt_progress_cb)(void *ctx, int done, int total);
/* Hashes the content (progress per piece, on the calling thread) and writes the .torrent.
   out_id receives the new torrent's id (41 bytes). */
bool rt_create_torrent_ex(const rt_create_params *p, void *ctx, rt_progress_cb progress, char *out_id,
                          char *err, size_t err_len);

/* ===== Network interfaces (getifaddrs + IPv6 address flags) ===== */

enum {
    RT_ADDR_TEMPORARY = 1 << 0,      /* RFC 4941 privacy address */
    RT_ADDR_DEPRECATED = 1 << 1,
    RT_ADDR_SECURED = 1 << 2,        /* RFC 7217 stable, cryptographically generated */
    RT_ADDR_AUTOCONF = 1 << 3,       /* SLAAC */
    RT_ADDR_DYNAMIC = 1 << 4,        /* DHCPv6 */
    RT_ADDR_TENTATIVE = 1 << 5,
    RT_ADDR_DUPLICATED = 1 << 6,
    RT_ADDR_DETACHED = 1 << 7,
    RT_ADDR_OPTIMISTIC = 1 << 8
};
typedef struct {
    const char *interface;
    int family;                      /* 4 or 6 */
    const char *address;             /* without scope suffix */
    int prefix_length;
    unsigned flags;                  /* RT_ADDR_* (IPv6 only) */
    bool interface_up;
    bool interface_running;
    bool loopback;
    bool point_to_point;
} rt_if_address;
typedef void (*rt_if_cb)(void *ctx, const rt_if_address *a);
void rt_enumerate_addresses(void *ctx, rt_if_cb cb);

#ifdef __cplusplus
}
#endif

#endif
