//! libcurl-impersonate v2.5.0 (curl 8.23.0) の手書き宣言。値は同梱の curl/curl.h と一致させる。

const sys = @import("sys.zig");

pub const CURL = opaque {};
pub const Code = c_int;
pub const Option = c_int;
pub const Info = c_int;
pub const Socket = sys.Socket;

pub const ERROR_SIZE = 256;
pub const SOCKET_BAD = sys.no_socket;

const LONG = 0;
const OBJECTPOINT = 10000;
const FUNCTIONPOINT = 20000;

pub const OPT_WRITEDATA: Option = OBJECTPOINT + 1;
pub const OPT_URL: Option = OBJECTPOINT + 2;
pub const OPT_PROXY: Option = OBJECTPOINT + 4;
pub const OPT_ERRORBUFFER: Option = OBJECTPOINT + 10;
pub const OPT_COOKIE: Option = OBJECTPOINT + 22;
pub const OPT_HEADERDATA: Option = OBJECTPOINT + 29;
pub const OPT_COOKIEFILE: Option = OBJECTPOINT + 31;
pub const OPT_ACCEPT_ENCODING: Option = OBJECTPOINT + 102;
pub const OPT_OPENSOCKETDATA: Option = OBJECTPOINT + 164;
pub const OPT_PROTOCOLS_STR: Option = OBJECTPOINT + 318;
pub const OPT_REDIR_PROTOCOLS_STR: Option = OBJECTPOINT + 319;
pub const OPT_COOKIELIST: Option = OBJECTPOINT + 135;
pub const OPT_IMPERSONATE: Option = OBJECTPOINT + 999;

pub const OPT_FOLLOWLOCATION: Option = LONG + 52;
pub const OPT_MAXREDIRS: Option = LONG + 68;
pub const OPT_HTTP_VERSION: Option = LONG + 84;
pub const OPT_BUFFERSIZE: Option = LONG + 98;
pub const OPT_NOSIGNAL: Option = LONG + 99;
pub const OPT_TIMEOUT_MS: Option = LONG + 155;
pub const OPT_CONNECTTIMEOUT_MS: Option = LONG + 156;

pub const OPT_WRITEFUNCTION: Option = FUNCTIONPOINT + 11;
pub const OPT_HEADERFUNCTION: Option = FUNCTIONPOINT + 79;
pub const OPT_OPENSOCKETFUNCTION: Option = FUNCTIONPOINT + 163;

/// 内部・プライベート IP へのリダイレクトを拒否しながら追従する。
pub const FOLLOW_SAFE: c_long = 4;

/// 版を固定せず、ライブラリに選ばせる。
pub const HTTP_VERSION_NONE: c_long = 0;

pub const INFO_EFFECTIVE_URL: Info = 0x100000 + 1;
pub const INFO_CONTENT_TYPE: Info = 0x100000 + 18;
pub const INFO_RESPONSE_CODE: Info = 0x200000 + 2;
/// `*SList` を受け取る。読み終えたら `curl_slist_free_all` で返す。
pub const INFO_COOKIELIST: Info = 0x400000 + 28;
pub const INFO_TOTAL_TIME_T: Info = 0x600000 + 50;

pub const E_OK: Code = 0;
pub const E_UNSUPPORTED_PROTOCOL: Code = 1;
pub const E_URL_MALFORMAT: Code = 3;
pub const E_COULDNT_RESOLVE_HOST: Code = 6;
pub const E_OUT_OF_MEMORY: Code = 27;
pub const E_OPERATION_TIMEDOUT: Code = 28;
pub const E_SSL_CONNECT_ERROR: Code = 35;
pub const E_TOO_MANY_REDIRECTS: Code = 47;
pub const E_PEER_FAILED_VERIFICATION: Code = 60;

/// `struct curl_sockaddr`。`addr` は可変長で、実際の長さは `addrlen`。
pub const SockAddr = extern struct {
    family: c_int,
    socktype: c_int,
    protocol: c_int,
    addrlen: c_uint,
    addr: extern union {
        family: c_ushort,
        bytes: [16]u8,
    },
};

/// `struct curl_slist`。
pub const SList = extern struct { data: [*:0]u8, next: ?*SList };

pub const DataFn = fn (ptr: [*]const u8, size: usize, nmemb: usize, userdata: ?*anyopaque) callconv(.c) usize;
pub const OpenSocketFn = fn (clientp: ?*anyopaque, purpose: c_int, address: *SockAddr) callconv(.c) Socket;

pub extern "c" fn curl_easy_init() ?*CURL;
pub extern "c" fn curl_easy_cleanup(handle: *CURL) void;
pub extern "c" fn curl_easy_perform(handle: *CURL) Code;
pub extern "c" fn curl_easy_setopt(handle: *CURL, option: Option, ...) Code;
pub extern "c" fn curl_easy_getinfo(handle: *CURL, info: Info, ...) Code;
pub extern "c" fn curl_slist_free_all(list: ?*SList) void;
