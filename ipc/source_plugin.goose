// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// External source plugin (`kometa_source_v1`) discovery, manifest validation,
// declarative `UiNode` schema, and `/ws/plugin` JSON wire codecs.
namespace kometa_ipc;

import std;
import os;
import json;

const SOURCE_PLUGIN_ABI:   const u8[:] = "kometa_source_v1";
const SOURCE_MAX_PLUGINS:  i64         = 16;
const SOURCE_MAX_SETTINGS: i64         = 16;
const SOURCE_MAX_OPTIONS:  i64         = 16;
const UI_MAX_NODES:        i64         = 128;
const UI_TEXT_CAP:         i64         = 16384;
const UI_MAX_DEPTH:        i64         = 16;
const UI_NODE_MAX_OPTIONS: i64         = 16;

// Discovery status of a `plugins/sources/<id>` manifest.
enum SourcePluginStatus {
    Ready,
    MissingBinary,
    UnsupportedPlatform,
    InvalidManifest,
    InvalidPath,
}

// Supported field types in `manifest.json` `settings_schema`.
enum PluginSettingType {
    String,
    Path,
    Secret,
    Bool,
    Int,
    Float,
    Select,
    CaptureDevice,
    OutputDevice,
}

// Enforcement flags declared by a source plugin manifest/handshake.
struct SourcePolicy {
    allow_dvr:           bool = false,
    allow_record:        bool = false,
    allow_restream:      bool = false,
    allow_crossfade:     bool = false,
    require_attribution: bool = true,
}

// Single user-configurable setting entry in `manifest.json` `settings_schema`.
struct PluginSettingsField {
    key:             u8[32]            = [0; 32],
    key_len:         u8                = 0,
    label:           u8[48]            = [0; 48],
    label_len:       u8                = 0,
    kind:            PluginSettingType = PluginSettingType.String,
    required:        bool              = false,
    default_val:     u8[128]           = [0; 128],
    default_len:     u8                = 0,
    placeholder:     u8[96]            = [0; 96],
    placeholder_len: u8                = 0,
    description:     u8[128]           = [0; 128],
    description_len: u8                = 0,
    options:         u8[48][16]        = [[0; 48]; 16],
    option_lens:     u8[16]            = [0; 16],
    option_count:    u8                = 0,
}

// Parsed and canonical-validated `manifest.json` descriptor for a source plugin.
struct PluginManifest {
    status:                SourcePluginStatus      = SourcePluginStatus.InvalidManifest,
    id:                    u8[32]                  = [0; 32],
    id_len:                u8                      = 0,
    name:                  u8[48]                  = [0; 48],
    name_len:              u8                      = 0,
    version:               u8[32]                  = [0; 32],
    version_len:           u8                      = 0,
    abi:                   u8[32]                  = [0; 32],
    abi_len:               u8                      = 0,
    entry_windows:         u8[128]                 = [0; 128],
    entry_windows_len:     u8                      = 0,
    entry_linux:           u8[128]                 = [0; 128],
    entry_linux_len:       u8                      = 0,
    entry_macos:           u8[128]                 = [0; 128],
    entry_macos_len:       u8                      = 0,
    plugin_dir:            u8[256]                 = [0; 256],
    plugin_dir_len:        u16                     = 0,
    entry_path:            u8[384]                 = [0; 384],
    entry_path_len:        u16                     = 0,
    manifest_path:         u8[384]                 = [0; 384],
    manifest_path_len:     u16                     = 0,
    attribution_label:     u8[32]                  = [0; 32],
    attribution_label_len: u8                      = 0,
    attribution_url:       u8[128]                 = [0; 128],
    attribution_url_len:   u8                      = 0,
    caps_mask:             u32                     = 0,
    policy:                SourcePolicy            = SourcePolicy { .. },
    settings:              PluginSettingsField[16] = [PluginSettingsField { .. }; 16],
    setting_count:         i64                     = 0,
    diag:                  u8[128]                 = [0; 128],
    diag_len:              u8                      = 0,
}

// Declarative plugin UI node kinds supported by `tui/ui_kit.goose`.
enum UiNodeKind {
    Window,
    Menu,
    Row,
    Col,
    Text,
    Button,
    Toggle,
    Select,
    Input,
    Slider,
    Progress,
    Kv,
    Cover,
    Divider,
}

// Semantic visual styling variants for declarative `UiNode`s.
enum UiVariant {
    Default,
    Accent,
    Ok,
    Warn,
    Danger,
    Dim,
}

// Byte range inside `UiTree.text_buf`.
struct UiSpan {
    off: u16 = 0,
    len: u16 = 0,
}

// Single node inside a flat-arena `UiTree`.
struct UiNode {
    kind:          UiNodeKind = UiNodeKind.Text,
    variant:       UiVariant  = UiVariant.Default,
    id:            UiSpan     = UiSpan { .. },
    label:         UiSpan     = UiSpan { .. },
    value:         UiSpan     = UiSpan { .. },
    placeholder:   UiSpan     = UiSpan { .. },
    action:        UiSpan     = UiSpan { .. },
    options:       UiSpan[16] = [UiSpan { .. }; 16],
    option_count:  u8         = 0,
    num_value:     f64        = 0.0,
    has_num_value: bool       = false,
    min_val:       f64        = 0.0,
    max_val:       f64        = 1.0,
    step_val:      f64        = 0.0,
    has_min:       bool       = false,
    has_max:       bool       = false,
    has_step:      bool       = false,
    checked:       bool       = false,
    disabled:      bool       = false,
    secret:        bool       = false,
    selected:      i64        = -1,
    parent_idx:    i16        = -1,
    first_child:   i16        = -1,
    next_sibling:  i16        = -1,
    child_count:   u8         = 0,
}

// Flat zero-heap arena storing up to 128 declarative `UiNode` elements and pooled UTF-8 text.
struct UiTree {
    nodes:      UiNode[128] = [UiNode { .. }; 128],
    node_count: i64         = 0,
    root_idx:   i16         = -1,
    text_buf:   u8[16384]   = [0; 16384],
    text_len:   u16         = 0,
}

// Discriminant returned by `plugin_ws_msg_type` for `/ws/plugin` JSON payloads.
enum PluginWsMsgKind {
    Unknown,
    PluginHello,
    PluginState,
    PluginQueue,
    PluginError,
    PluginUi,
    HostConfig,
    HostCommand,
    HostUiAction,
    HostShutdown,
}

// Typed key/value entry inside `HostConfigMsg.settings`.
enum HostSettingValKind {
    Str,
    Bool,
    Int,
    Num,
}

struct HostConfigSetting {
    key:      u8[32]             = [0; 32],
    key_len:  u8                 = 0,
    kind:     HostSettingValKind = HostSettingValKind.Str,
    str_val:  u8[256]            = [0; 256],
    str_len:  u16                = 0,
    bool_val: bool               = false,
    int_val:  i64                = 0,
    num_val:  f64                = 0.0,
}

// `host_config` payload sent over `/ws/plugin` to initialize/reconfigure a source plugin.
struct HostConfigMsg {
    id:                   u8[32]                = [0; 32],
    id_len:               u8                    = 0,
    data_dir:             u8[256]               = [0; 256],
    data_dir_len:         u16                   = 0,
    output_device_id:     u8[128]               = [0; 128],
    output_device_id_len: u8                    = 0,
    settings:             HostConfigSetting[16] = [HostConfigSetting { .. }; 16],
    setting_count:        i64                   = 0,
}

// Commands dispatched from host to source plugin via `host_command`.
enum HostCommandKind {
    Play,
    Pause,
    Toggle,
    Next,
    Prev,
    Seek,
    SetVolume,
    SetShuffle,
    SetRepeat,
    PlayQueueIdx,
    Activate,
    Deactivate,
    Restart,
}

// `host_command` payload sent over `/ws/plugin`.
struct HostCommandMsg {
    command:     HostCommandKind = HostCommandKind.Play,
    position_ms: u64             = 0,
    volume:      u8              = 0,
    enabled:     bool            = false,
    mode:        u8              = 0,
    index:       i64             = 0,
    uri:         u8[256]         = [0; 256],
    uri_len:     u16             = 0,
}

// `host_ui_action` payload sent over `/ws/plugin` when a user interacts with a declarative `UiNode`.
struct HostUiActionMsg {
    id:         u8[32]  = [0; 32],
    id_len:     u8      = 0,
    action:     u8[48]  = [0; 48],
    action_len: u8      = 0,
    value:      u8[256] = [0; 256],
    value_len:  u16     = 0,
}

// Returns `true` when `s` matches `[a-z0-9_-]{1,32}`.
fn is_valid_plugin_id(s: const u8[:]) -> bool {
    guard s.len >= 1 && s.len <= 32 else { return false; }
    for b in s {
        let ok = (b >= 'a' && b <= 'z') || (b >= '0' && b <= '9') || b == '_' || b == '-';
        if !ok { return false; }
    }
    return true;
}

// Returns `true` when `s` is a valid `https://` URL without control characters or whitespace.
fn is_safe_https_url(s: const u8[:]) -> bool {
    guard s.len > 8 && starts_with(s, "https://") else { return false; }
    let first = s[8];
    if first == '/' || first == '.' || first == ':' { return false; }
    for b in s {
        if b <= 0x20 || b == 0x7F || b == '"' || b == '<' || b == '>' {
            return false;
        }
    }
    return true;
}

// Rejects empty filenames, `.` / `..`, path separators (`/`, `\`), drive letters (`:`), and control bytes.
fn is_safe_entry_name(s: const u8[:]) -> bool {
    guard s.len >= 1 && s.len <= 128 else { return false; }
    if s == "." || s == ".." { return false; }
    if find(s, "..") >= 0 { return false; }
    for b in s {
        if b < 0x20 || b == 0x7F || b == '/' || b == '\\' || b == ':' {
            return false;
        }
    }
    return true;
}

fn ipc_ascii_lower(c: u8) -> u8 {
    return if c >= 'A' && c <= 'Z' { c + ('a' - 'A') } else { c };
}

fn ipc_eq_path_prefix(a: const u8[:], b: const u8[:], fold_case: bool) -> bool {
    guard a.len == b.len else { return false; }
    if !fold_case {
        return a == b;
    }
    for i in a.len {
        if ipc_ascii_lower(a[i]) != ipc_ascii_lower(b[i]) {
            return false;
        }
    }
    return true;
}

// Verifies that canonical `child_canon` lies strictly inside canonical `dir_canon`.
fn is_canonical_child_path(dir_canon: const u8[:], child_canon: const u8[:], fold_case: bool) -> bool {
    guard dir_canon.len > 0 && child_canon.len > dir_canon.len else { return false; }
    guard ipc_eq_path_prefix(child_canon[..dir_canon.len], dir_canon, fold_case) else {
        return false;
    }
    if dir_canon[dir_canon.len - 1] == '/' {
        return child_canon.len > dir_canon.len;
    }
    return child_canon[dir_canon.len] == '/' && child_canon.len > dir_canon.len + 1;
}

fn setting_type_from_str(s: const u8[:]) -> PluginSettingType, bool {
    if s == "string" { return PluginSettingType.String, true; }
    if s == "path" { return PluginSettingType.Path, true; }
    if s == "secret" { return PluginSettingType.Secret, true; }
    if s == "bool" { return PluginSettingType.Bool, true; }
    if s == "int" { return PluginSettingType.Int, true; }
    if s == "float" { return PluginSettingType.Float, true; }
    if s == "select" { return PluginSettingType.Select, true; }
    if s == "capture_device" { return PluginSettingType.CaptureDevice, true; }
    if s == "output_device" { return PluginSettingType.OutputDevice, true; }
    return PluginSettingType.String, false;
}

fn setting_type_name(t: PluginSettingType) -> const u8[:] {
    return match t {
        String => "string",
        Path => "path",
        Secret => "secret",
        Bool => "bool",
        Int => "int",
        Float => "float",
        Select => "select",
        CaptureDevice => "capture_device",
        OutputDevice => "output_device",
    };
}

fn capability_bit_for_name(s: const u8[:]) -> u32 {
    if s == "play" { return PLUGIN_CAP_PLAY; }
    if s == "pause" { return PLUGIN_CAP_PAUSE; }
    if s == "next" { return PLUGIN_CAP_NEXT; }
    if s == "prev" { return PLUGIN_CAP_PREV; }
    if s == "seek" { return PLUGIN_CAP_SEEK; }
    if s == "volume" { return PLUGIN_CAP_VOLUME; }
    if s == "shuffle" { return PLUGIN_CAP_SHUFFLE; }
    if s == "repeat" { return PLUGIN_CAP_REPEAT; }
    if s == "queue" { return PLUGIN_CAP_QUEUE; }
    if s == "toggle" { return PLUGIN_CAP_TOGGLE; }
    if s == "plugin_ui" { return PLUGIN_CAP_UI; }
    return 0;
}

fn action_bit_for_name(s: const u8[:]) -> u16 {
    if s == "play" { return PLUGIN_ACT_PLAY; }
    if s == "pause" { return PLUGIN_ACT_PAUSE; }
    if s == "next" { return PLUGIN_ACT_NEXT; }
    if s == "prev" { return PLUGIN_ACT_PREV; }
    if s == "seek" { return PLUGIN_ACT_SEEK; }
    if s == "volume" { return PLUGIN_ACT_VOLUME; }
    if s == "shuffle" { return PLUGIN_ACT_SHUFFLE; }
    if s == "repeat" { return PLUGIN_ACT_REPEAT; }
    if s == "queue" { return PLUGIN_ACT_QUEUE; }
    if s == "toggle" { return PLUGIN_ACT_TOGGLE; }
    return 0;
}

fn plugin_status_from_str(s: const u8[:]) -> u8, bool {
    if s == "idle" || s == "stopped" { return PLUGIN_STATUS_STOPPED, true; }
    if s == "playing" { return PLUGIN_STATUS_PLAYING, true; }
    if s == "paused" { return PLUGIN_STATUS_PAUSED, true; }
    if s == "buffering" { return PLUGIN_STATUS_BUFFERING, true; }
    return PLUGIN_STATUS_STOPPED, false;
}

fn plugin_status_name(st: u8) -> const u8[:] {
    if st == PLUGIN_STATUS_PLAYING { return "playing"; }
    if st == PLUGIN_STATUS_PAUSED { return "paused"; }
    if st == PLUGIN_STATUS_BUFFERING { return "buffering"; }
    return "stopped";
}

fn plugin_repeat_from_str(s: const u8[:]) -> u8, bool {
    if s == "off" { return PLUGIN_REPEAT_OFF, true; }
    if s == "context" { return PLUGIN_REPEAT_CONTEXT, true; }
    if s == "track" { return PLUGIN_REPEAT_TRACK, true; }
    return PLUGIN_REPEAT_OFF, false;
}

fn plugin_repeat_name(rp: u8) -> const u8[:] {
    if rp == PLUGIN_REPEAT_CONTEXT { return "context"; }
    if rp == PLUGIN_REPEAT_TRACK { return "track"; }
    return "off";
}

fn read_scalar_as_text(r: json::Reader&, scratch: u8[>..]&, out: u8[:], out_len: u8&) -> bool {
    let ch = json::peek(r);
    if ch == '"' {
        ipc_set_text8(out, out_len, json::read_string(r, scratch));
        return true;
    }
    if ch == 't' || ch == 'f' {
        let bv = json::read_bool(r);
        ipc_set_text8(out, out_len, if bv { "true" } else { "false" });
        return true;
    }
    if ch == 'n' {
        json::skip(r);
        out_len = 0;
        return true;
    }
    if ch == '-' || (ch >= '0' && ch <= '9') {
        let fv = json::read_number(r);
        var buf: u8[>..] = [];
        json::format_number(buf, fv);
        ipc_set_text8(out, out_len, buf[..]);
        return true;
    }
    json::skip(r);
    return false;
}

fn read_setting_field(r: json::Reader&, scratch: u8[>..]&, out: PluginSettingsField&) -> bool {
    out = PluginSettingsField { .. };
    var has_key = false;
    var has_type = false;
    var bad_type = false;
    json::each_member(r) { key =>
        if key == "key" {
            let k = json::read_string(r, scratch);
            if k.len > 0 && k.len <= 32 {
                ipc_set_text8(out.key, out.key_len, k);
                has_key = true;
            }
        } else if key == "label" {
            ipc_set_text8(out.label, out.label_len, json::read_string(r, scratch));
        } else if key == "type" {
            let t, ok_t = setting_type_from_str(json::read_string(r, scratch));
            if ok_t {
                out.kind = t;
                has_type = true;
            } else {
                bad_type = true;
            }
        } else if key == "required" {
            out.required = json::read_bool(r);
        } else if key == "default" {
            let _ = read_scalar_as_text(r, scratch, out.default_val[..], out.default_len);
        } else if key == "placeholder" {
            ipc_set_text8(out.placeholder, out.placeholder_len, json::read_string(r, scratch));
        } else if key == "description" {
            ipc_set_text8(out.description, out.description_len, json::read_string(r, scratch));
        } else if key == "options" {
            json::each_element(r) {
                let opt = json::read_string(r, scratch);
                let idx = out.option_count as i64;
                if idx < SOURCE_MAX_OPTIONS {
                    var ln: u8 = 0;
                    ipc_set_text8(out.options[idx][..], ln, opt);
                    out.option_lens[idx] = ln;
                    out.option_count = (idx + 1) as! u8;
                }
            };
        } else {
            json::skip(r);
        }
    };
    return has_key && has_type && !bad_type;
}

// Parses and validates a `manifest.json` payload against `plugin_dir` containment and policy rules.
//
// Example:
//     var m = kometa_ipc::PluginManifest { .. };
//     assert(kometa_ipc::manifest_parse(raw_json, plugin_dir, m));
fn manifest_parse(raw: const u8[:], plugin_dir: const u8[:], out: PluginManifest&) -> bool {
    out = PluginManifest { status: SourcePluginStatus.InvalidManifest, .. };
    var committed = false;
    defer if !committed {
        let st = out.status;
        let dg = out.diag;
        let dln = out.diag_len;
        out = PluginManifest { status: st, diag: dg, diag_len: dln, .. };
    }

    var r = json::reader(raw);
    var scratch: u8[>..] = [];
    var id_raw:  u8[>..] = [];
    var abi_raw: u8[>..] = [];
    var url_raw: u8[>..] = [];
    var ew_raw:  u8[>..] = [];
    var el_raw:  u8[>..] = [];
    var em_raw:  u8[>..] = [];
    var bad_setting = false;

    json::each_member(r) { key =>
        if key == "id" {
            id_raw.clear();
            id_raw.append(json::read_string(r, scratch));
        } else if key == "name" {
            ipc_set_text8(out.name, out.name_len, json::read_string(r, scratch));
        } else if key == "version" {
            ipc_set_text8(out.version, out.version_len, json::read_string(r, scratch));
        } else if key == "abi" {
            abi_raw.clear();
            abi_raw.append(json::read_string(r, scratch));
        } else if key == "entry_windows" {
            ew_raw.clear();
            ew_raw.append(json::read_string(r, scratch));
        } else if key == "entry_linux" {
            el_raw.clear();
            el_raw.append(json::read_string(r, scratch));
        } else if key == "entry_macos" {
            em_raw.clear();
            em_raw.append(json::read_string(r, scratch));
        } else if key == "attribution_label" {
            ipc_set_text8(out.attribution_label, out.attribution_label_len, json::read_string(r, scratch));
        } else if key == "attribution_url" {
            url_raw.clear();
            url_raw.append(json::read_string(r, scratch));
        } else if key == "capabilities" {
            let pk = json::peek(r);
            if pk == '[' {
                json::each_element(r) {
                    out.caps_mask |= capability_bit_for_name(json::read_string(r, scratch));
                };
            } else if pk == '{' {
                json::each_member(r) { ckey =>
                    if json::read_bool(r) {
                        out.caps_mask |= capability_bit_for_name(ckey);
                    }
                };
            } else {
                json::skip(r);
            }
        } else if key == "policy" {
            json::each_member(r) { pkey =>
                if pkey == "allow_dvr" { out.policy.allow_dvr = json::read_bool(r); }
                else if pkey == "allow_record" { out.policy.allow_record = json::read_bool(r); }
                else if pkey == "allow_restream" { out.policy.allow_restream = json::read_bool(r); }
                else if pkey == "allow_crossfade" { out.policy.allow_crossfade = json::read_bool(r); }
                else if pkey == "require_attribution" { out.policy.require_attribution = json::read_bool(r); }
                else { json::skip(r); }
            };
        } else if key == "settings_schema" {
            json::each_element(r) {
                var fld = PluginSettingsField { .. };
                if !read_setting_field(r, scratch, fld) {
                    bad_setting = true;
                } else if out.setting_count < SOURCE_MAX_SETTINGS {
                    out.settings[out.setting_count] = fld;
                    out.setting_count += 1;
                }
            };
        } else {
            json::skip(r);
        }
    };

    guard json::finish(r) && !bad_setting else {
        ipc_set_text8(out.diag, out.diag_len, "invalid manifest JSON or settings_schema");
        return false;
    }
    guard is_valid_plugin_id(id_raw[..]) else {
        ipc_set_text8(out.diag, out.diag_len, "invalid plugin id");
        return false;
    }
    guard out.name_len > 0 && abi_raw[..] == SOURCE_PLUGIN_ABI else {
        ipc_set_text8(out.diag, out.diag_len, "missing name or unsupported ABI");
        return false;
    }
    if url_raw.len > 0 {
        guard is_safe_https_url(url_raw[..]) else {
            ipc_set_text8(out.diag, out.diag_len, "attribution_url must start with https://");
            return false;
        }
    }

    if ew_raw.len > 0 {
        guard is_safe_entry_name(ew_raw[..]) else {
            out.status = SourcePluginStatus.InvalidPath;
            ipc_set_text8(out.diag, out.diag_len, "unsafe entry_windows filename");
            return false;
        }
        ipc_set_text8(out.entry_windows, out.entry_windows_len, ew_raw[..]);
    }
    if el_raw.len > 0 {
        guard is_safe_entry_name(el_raw[..]) else {
            out.status = SourcePluginStatus.InvalidPath;
            ipc_set_text8(out.diag, out.diag_len, "unsafe entry_linux filename");
            return false;
        }
        ipc_set_text8(out.entry_linux, out.entry_linux_len, el_raw[..]);
    }
    if em_raw.len > 0 {
        guard is_safe_entry_name(em_raw[..]) else {
            out.status = SourcePluginStatus.InvalidPath;
            ipc_set_text8(out.diag, out.diag_len, "unsafe entry_macos filename");
            return false;
        }
        ipc_set_text8(out.entry_macos, out.entry_macos_len, em_raw[..]);
    }

    ipc_set_text8(out.id, out.id_len, id_raw[..]);
    ipc_set_text8(out.abi, out.abi_len, abi_raw[..]);
    ipc_set_text8(out.attribution_url, out.attribution_url_len, url_raw[..]);

    var dir_canon: u8[>..] = [];
    var dir_kind = PathKind.Missing;
    guard proc_canonical_path(plugin_dir, dir_canon, dir_kind) && dir_kind == PathKind.Dir else {
        out.status = SourcePluginStatus.InvalidPath;
        ipc_set_text8(out.diag, out.diag_len, "plugin directory not found");
        return false;
    }
    ipc_set_text16(out.plugin_dir, out.plugin_dir_len, dir_canon[..]);

    var mf_joined: u8[>..] = [];
    ipc_path_join(dir_canon[..], "manifest.json", mf_joined);
    ipc_set_text16(out.manifest_path, out.manifest_path_len, mf_joined[..]);

    let plat = proc_platform();
    let entry_name = match plat {
        Windows => ipc_text(out.entry_windows, out.entry_windows_len),
        MacOS => ipc_text(out.entry_macos, out.entry_macos_len),
        Linux => ipc_text(out.entry_linux, out.entry_linux_len),
    };
    if entry_name.len == 0 {
        out.status = SourcePluginStatus.UnsupportedPlatform;
        ipc_set_text8(out.diag, out.diag_len, "no entry defined for host platform");
        committed = true;
        return true;
    }

    var candidate: u8[>..] = [];
    ipc_path_join(dir_canon[..], entry_name, candidate);
    var entry_canon: u8[>..] = [];
    var entry_kind = PathKind.Missing;
    if !proc_canonical_path(candidate[..], entry_canon, entry_kind) {
        out.status = SourcePluginStatus.MissingBinary;
        ipc_set_text8(out.diag, out.diag_len, str("missing binary: ", entry_name)[..]);
        committed = true;
        return true;
    }
    let fold_case = (plat == ProcPlatform.Windows);
    guard entry_kind == PathKind.File && is_canonical_child_path(dir_canon[..], entry_canon[..], fold_case) else {
        out.status = SourcePluginStatus.InvalidPath;
        ipc_set_text8(out.diag, out.diag_len, "entry path escapes plugin directory");
        return false;
    }

    ipc_set_text16(out.entry_path, out.entry_path_len, entry_canon[..]);
    out.status = SourcePluginStatus.Ready;
    committed = true;
    return true;
}

fn manifest_find_id(out: const PluginManifest[:], id: const u8[:]) -> i64 {
    for &m, i in out {
        if ipc_text(m.id, m.id_len) == id {
            return i;
        }
    }
    return -1;
}

fn discover_try_plugin_dir(
    sources_dir: const u8[:],
    sub:         const u8[:],
    pdir:        u8[>..]&,
    mpath:       u8[>..]&,
    raw:         u8[>..]&,
    out:         PluginManifest[>..]&,
) -> bool {
    guard sub.len > 0 && is_valid_plugin_id(sub) else { return false; }
    let prev = manifest_find_id(out[..], sub);
    if prev >= 0 && out[prev].status == SourcePluginStatus.Ready { return false; }
    guard prev >= 0 || out.len < SOURCE_MAX_PLUGINS else { return false; }
    ipc_path_join(sources_dir, sub, pdir);
    guard is_dir(pdir[..]) else { return false; }
    ipc_path_join(pdir[..], "manifest.json", mpath);
    guard file_exists(mpath[..]) else { return false; }
    raw.clear();
    guard read_file(mpath[..], raw) && raw.len > 0 && raw.len <= 65536 else { return false; }
    var mf = PluginManifest { .. };
    guard manifest_parse(raw[..], pdir[..], mf) else { return false; }
    let id = ipc_text(mf.id, mf.id_len);
    guard id == sub else { return false; }
    if prev >= 0 {
        if out[prev].status != SourcePluginStatus.Ready && mf.status == SourcePluginStatus.Ready {
            out[prev] = mf;
            return true;
        }
        return false;
    }
    out.push(mf);
    return true;
}

// Scans a single `<sources_dir>` directory for `<plugin_id>/manifest.json` plugins.
fn discover_source_plugins_in_dir(sources_dir: const u8[:], out: PluginManifest[>..]&) -> i64 {
    guard sources_dir.len > 0 && is_dir(sources_dir) else { return 0; }
    var listing: u8[>..] = [];
    guard list_dir(sources_dir, listing) else { return 0; }

    var added: i64     = 0;
    var pdir:  u8[>..] = [];
    var mpath: u8[>..] = [];
    var raw:   u8[>..] = [];

    each_split(listing[..], '\n') { line =>
        let sub = trim(line);
        let before = out.len;
        if discover_try_plugin_dir(sources_dir, sub, pdir, mpath, raw, out) && out.len > before {
            added += 1;
        }
    };
    return added;
}

// Scans `<exe_dir>/plugins/sources/`, `<cwd>/plugins/sources/`, and `<data_dir>/plugins/sources/`
// in order, deduplicating canonical root paths and plugin IDs (upgrading an earlier non-`Ready`
// entry if a later root provides a `Ready` manifest). Returns total plugins found.
fn discover_source_plugins(data_dir_override: const u8[:], out: PluginManifest[>..]&) -> i64 {
    out.clear();
    var roots:      u8[512][3] = [[0; 512]; 3];
    var root_lens:  u16[3]     = [0; 3];
    var root_count: i64        = 0;

    var base:  u8[>..] = [];
    var pdir:  u8[>..] = [];
    var sdir:  u8[>..] = [];
    var canon: u8[>..] = [];

    fn add_root(b: const u8[:]) {
        guard b.len > 0 && root_count < 3 else { return; }
        ipc_path_join(b, "plugins", pdir);
        ipc_path_join(pdir[..], "sources", sdir);
        var kind = PathKind.Missing;
        guard proc_canonical_path(sdir[..], canon, kind) && kind == PathKind.Dir else { return; }
        let fold = (proc_platform() == ProcPlatform.Windows);
        for i in root_count {
            if ipc_eq_path_prefix(roots[i][..root_lens[i]], canon[..], fold) { return; }
        }
        ipc_set_text16(roots[root_count][..], root_lens[root_count], canon[..]);
        root_count += 1;
    }

    if proc_exe_dir(base) { add_root(base[..]); }
    if proc_cwd(base) { add_root(base[..]); }
    if resolve_data_dir(data_dir_override, base) { add_root(base[..]); }

    for i in root_count {
        let _ = discover_source_plugins_in_dir(roots[i][..root_lens[i]], out);
    }
    return out.len;
}

// Encodes discovered manifests into `DaemonSourcesListJson` (`GET /api/v1/sources`).
// Secret schema defaults are never emitted in plaintext.
fn sources_list_encode_json(
    manifests: const PluginManifest[:],
    active_id: const u8[:],
    out:       DaemonSourcesListJson&,
    rev:       u64 = 0,
) -> bool {
    out = DaemonSourcesListJson { rev: rev, .. };
    var buf: u8[>..] = [];
    buf.push('{');
    json_kv_int(buf, false, "rev", rev as! i64);
    json_kv_str(buf, true, "active", active_id);
    buf.append(",\"sources\":[");
    for &m, idx in manifests {
        if idx > 0 { buf.push(','); }
        let id = ipc_text(m.id, m.id_len);
        let st_s = match m.status {
            Ready => "ready",
            MissingBinary => "missing_binary",
            UnsupportedPlatform => "unsupported_platform",
            InvalidManifest => "invalid_manifest",
            InvalidPath => "invalid_path",
        };
        buf.push('{');
        json_kv_str(buf, false, "id", id);
        json_kv_str(buf, true, "name", ipc_text(m.name, m.name_len));
        json_kv_str(buf, true, "version", ipc_text(m.version, m.version_len));
        json_kv_str(buf, true, "abi", ipc_text(m.abi, m.abi_len));
        json_kv_str(buf, true, "status", st_s);
        json_kv_bool(buf, true, "active", active_id.len > 0 && id == active_id);
        json_kv_str(buf, true, "diag", ipc_text(m.diag, m.diag_len));
        json_kv_str(buf, true, "attribution_label", ipc_text(m.attribution_label, m.attribution_label_len));
        json_kv_str(buf, true, "attribution_url", ipc_text(m.attribution_url, m.attribution_url_len));
        json_kv_int(buf, true, "capabilities", m.caps_mask);
        buf.append(",\"policy\":{");
        json_kv_bool(buf, false, "allow_dvr", m.policy.allow_dvr);
        json_kv_bool(buf, true, "allow_record", m.policy.allow_record);
        json_kv_bool(buf, true, "allow_restream", m.policy.allow_restream);
        json_kv_bool(buf, true, "allow_crossfade", m.policy.allow_crossfade);
        json_kv_bool(buf, true, "require_attribution", m.policy.require_attribution);
        buf.append("},\"settings_schema\":[");
        let sc = clamp(m.setting_count, 0, SOURCE_MAX_SETTINGS);
        for j in sc {
            if j > 0 { buf.push(','); }
            let f .= m.settings[j];
            buf.push('{');
            json_kv_str(buf, false, "key", ipc_text(f.key, f.key_len));
            json_kv_str(buf, true, "label", ipc_text(f.label, f.label_len));
            json_kv_str(buf, true, "type", setting_type_name(f.kind));
            json_kv_bool(buf, true, "required", f.required);
            let def_v = if f.kind == PluginSettingType.Secret { "" } else { ipc_text(f.default_val, f.default_len) };
            json_kv_str(buf, true, "default", def_v);
            json_kv_str(buf, true, "placeholder", ipc_text(f.placeholder, f.placeholder_len));
            json_kv_str(buf, true, "description", ipc_text(f.description, f.description_len));
            buf.append(",\"options\":[");
            let oc = clamp(f.option_count as i64, 0, SOURCE_MAX_OPTIONS);
            for k in oc {
                if k > 0 { buf.push(','); }
                json::format_string(buf, ipc_text(f.options[k][..], f.option_lens[k]));
            }
            buf.append("]}");
        }
        buf.append("]}");
    }
    buf.append("]}");
    guard buf.len <= out.data.len else { return false; }
    ipc_set_text16(out.data, out.len, buf[..]);
    return true;
}

fn ui_node_kind_from_str(s: const u8[:]) -> UiNodeKind, bool {
    if s == "window" { return UiNodeKind.Window, true; }
    if s == "menu" { return UiNodeKind.Menu, true; }
    if s == "row" { return UiNodeKind.Row, true; }
    if s == "col" { return UiNodeKind.Col, true; }
    if s == "text" { return UiNodeKind.Text, true; }
    if s == "button" { return UiNodeKind.Button, true; }
    if s == "toggle" { return UiNodeKind.Toggle, true; }
    if s == "select" { return UiNodeKind.Select, true; }
    if s == "input" { return UiNodeKind.Input, true; }
    if s == "slider" { return UiNodeKind.Slider, true; }
    if s == "progress" { return UiNodeKind.Progress, true; }
    if s == "kv" { return UiNodeKind.Kv, true; }
    if s == "cover" { return UiNodeKind.Cover, true; }
    if s == "divider" { return UiNodeKind.Divider, true; }
    return UiNodeKind.Text, false;
}

fn ui_node_kind_name(k: UiNodeKind) -> const u8[:] {
    return match k {
        Window => "window",
        Menu => "menu",
        Row => "row",
        Col => "col",
        Text => "text",
        Button => "button",
        Toggle => "toggle",
        Select => "select",
        Input => "input",
        Slider => "slider",
        Progress => "progress",
        Kv => "kv",
        Cover => "cover",
        Divider => "divider",
    };
}

fn ui_variant_from_str(s: const u8[:]) -> UiVariant, bool {
    if s == "default" || s.len == 0 { return UiVariant.Default, true; }
    if s == "accent" { return UiVariant.Accent, true; }
    if s == "ok" { return UiVariant.Ok, true; }
    if s == "warn" { return UiVariant.Warn, true; }
    if s == "danger" { return UiVariant.Danger, true; }
    if s == "dim" { return UiVariant.Dim, true; }
    return UiVariant.Default, false;
}

fn ui_variant_name(v: UiVariant) -> const u8[:] {
    return match v {
        Default => "default",
        Accent => "accent",
        Ok => "ok",
        Warn => "warn",
        Danger => "danger",
        Dim => "dim",
    };
}

// Returns the string view for a `UiSpan` stored inside `tree.text_buf`.
inline fn span_text(tree: const UiTree&, sp: UiSpan) -> const u8[:] {
    let start = clamp(sp.off as i64, 0, tree.text_len);
    let end = clamp((sp.off as i64) + sp.len, start, tree.text_len);
    return tree.text_buf[start..end];
}

// Returns the `id` string for node `idx` inside `tree`.
inline fn node_id(tree: const UiTree&, idx: i64) -> const u8[:] {
    guard idx >= 0 && idx < tree.node_count else { return ""; }
    return tree.span_text(tree.nodes[idx].id);
}

// Returns the `label` string for node `idx` inside `tree`.
inline fn node_label(tree: const UiTree&, idx: i64) -> const u8[:] {
    guard idx >= 0 && idx < tree.node_count else { return ""; }
    return tree.span_text(tree.nodes[idx].label);
}

// Returns the string `value` for node `idx` inside `tree`.
inline fn node_value(tree: const UiTree&, idx: i64) -> const u8[:] {
    guard idx >= 0 && idx < tree.node_count else { return ""; }
    return tree.span_text(tree.nodes[idx].value);
}

// Returns the `placeholder` string for node `idx` inside `tree`.
inline fn node_placeholder(tree: const UiTree&, idx: i64) -> const u8[:] {
    guard idx >= 0 && idx < tree.node_count else { return ""; }
    return tree.span_text(tree.nodes[idx].placeholder);
}

// Returns the `action` string for node `idx` inside `tree`.
inline fn node_action(tree: const UiTree&, idx: i64) -> const u8[:] {
    guard idx >= 0 && idx < tree.node_count else { return ""; }
    return tree.span_text(tree.nodes[idx].action);
}

// Returns option `opt_idx` for a `select`/`menu` node `idx` inside `tree`.
inline fn node_option(tree: const UiTree&, idx: i64, opt_idx: i64) -> const u8[:] {
    guard idx >= 0 && idx < tree.node_count else { return ""; }
    guard opt_idx >= 0 && opt_idx < tree.nodes[idx].option_count else { return ""; }
    return tree.span_text(tree.nodes[idx].options[opt_idx]);
}

// Appends UTF-8 `s` into `tree.text_buf` at a UTF-8 boundary and returns its span.
fn add_text(tree: UiTree&, s: const u8[:]) -> UiSpan, bool {
    if s.len == 0 {
        return UiSpan { off: tree.text_len, len: 0 }, true;
    }
    let off = tree.text_len as i64;
    let rem = UI_TEXT_CAP - off;
    guard rem > 0 else { return UiSpan { .. }, false; }
    let n = ipc_utf8_clamp_len(s, rem);
    guard n > 0 else { return UiSpan { .. }, false; }
    for i in n {
        tree.text_buf[off + i] = s[i];
    }
    tree.text_len = (off + n) as! u16;
    return UiSpan { off: off as! u16, len: n as! u16 }, true;
}

// Appends a new `UiNode` of `kind` under `parent_idx` (`-1` for root) and returns its node index or `-1`.
fn add_node(tree: UiTree&, parent_idx: i16, kind: UiNodeKind) -> i16 {
    guard tree.node_count < UI_MAX_NODES else { return -1; }
    let idx = tree.node_count as! i16;
    tree.nodes[idx] = UiNode { kind: kind, parent_idx: parent_idx, .. };
    tree.node_count += 1;
    if parent_idx < 0 {
        if tree.root_idx < 0 {
            tree.root_idx = idx;
        }
        return idx;
    }
    let pidx = parent_idx as i64;
    guard pidx < idx else { return -1; }
    if tree.nodes[pidx].first_child < 0 {
        tree.nodes[pidx].first_child = idx;
    } else {
        var cur = tree.nodes[pidx].first_child;
        var guard_steps: i64 = 0;
        while cur >= 0 && tree.nodes[cur].next_sibling >= 0 && guard_steps < UI_MAX_NODES {
            cur = tree.nodes[cur].next_sibling;
            guard_steps += 1;
        }
        if cur >= 0 {
            tree.nodes[cur].next_sibling = idx;
        }
    }
    if (tree.nodes[pidx].child_count as i64) < 255 {
        tree.nodes[pidx].child_count += 1;
    }
    return idx;
}

fn set_node_id(tree: UiTree&, idx: i64, s: const u8[:]) -> bool {
    guard idx >= 0 && idx < tree.node_count else { return false; }
    let sp, ok = tree.add_text(s);
    guard ok else { return false; }
    tree.nodes[idx].id = sp;
    return true;
}

fn set_node_label(tree: UiTree&, idx: i64, s: const u8[:]) -> bool {
    guard idx >= 0 && idx < tree.node_count else { return false; }
    let sp, ok = tree.add_text(s);
    guard ok else { return false; }
    tree.nodes[idx].label = sp;
    return true;
}

fn set_node_value(tree: UiTree&, idx: i64, s: const u8[:]) -> bool {
    guard idx >= 0 && idx < tree.node_count else { return false; }
    let sp, ok = tree.add_text(s);
    guard ok else { return false; }
    tree.nodes[idx].value = sp;
    tree.nodes[idx].has_num_value = false;
    return true;
}

fn set_node_num_value(tree: UiTree&, idx: i64, v: f64) -> bool {
    guard idx >= 0 && idx < tree.node_count else { return false; }
    var buf: u8[>..] = [];
    json::format_number(buf, v);
    let sp, ok = tree.add_text(buf[..]);
    guard ok else { return false; }
    tree.nodes[idx].value = sp;
    tree.nodes[idx].num_value = v;
    tree.nodes[idx].has_num_value = true;
    return true;
}

fn set_node_placeholder(tree: UiTree&, idx: i64, s: const u8[:]) -> bool {
    guard idx >= 0 && idx < tree.node_count else { return false; }
    let sp, ok = tree.add_text(s);
    guard ok else { return false; }
    tree.nodes[idx].placeholder = sp;
    return true;
}

fn set_node_action(tree: UiTree&, idx: i64, s: const u8[:]) -> bool {
    guard idx >= 0 && idx < tree.node_count else { return false; }
    let sp, ok = tree.add_text(s);
    guard ok else { return false; }
    tree.nodes[idx].action = sp;
    return true;
}

fn add_node_option(tree: UiTree&, idx: i64, opt: const u8[:]) -> bool {
    guard idx >= 0 && idx < tree.node_count else { return false; }
    let oc = tree.nodes[idx].option_count as i64;
    guard oc < UI_NODE_MAX_OPTIONS else { return false; }
    let sp, ok = tree.add_text(opt);
    guard ok else { return false; }
    tree.nodes[idx].options[oc] = sp;
    tree.nodes[idx].option_count = (oc + 1) as! u8;
    return true;
}

struct UiParseWork {
    jnode:  json::Node? = null,
    ui_idx: i16         = -1,
    depth:  i64         = 0,
}

fn ui_populate_node_from_json(
    tree:   UiTree&,
    ui_idx: i64,
    jnode:  json::Node?,
    depth:  i64,
    stack:  UiParseWork[128]&,
    sp:     i64&,
) -> bool {
    guard jnode else { return false; }
    match jnode.val {
        Obj => {},
        _ => { return false; },
    }
    var has_kind = false;
    var kind_set_by_kind = false;
    var has_label = false;
    var sel_buf:       u8[128]     = [0; 128];
    var sel_len:       u8          = 0;
    var children_node: json::Node? = null;

    var c = jnode.first;
    while c {
        let k = c.key;
        if k == "kind" || (k == "type" && !kind_set_by_kind) {
            let ks, ok_s = json::as_string(c);
            guard ok_s else { return false; }
            let kd, ok_k = ui_node_kind_from_str(ks);
            guard ok_k else { return false; }
            tree.nodes[ui_idx].kind = kd;
            has_kind = true;
            if k == "kind" { kind_set_by_kind = true; }
        } else if k == "id" {
            let s, ok_s = json::as_string(c);
            if ok_s { guard tree.set_node_id(ui_idx, s) else { return false; } }
        } else if k == "label" {
            let s, ok_s = json::as_string(c);
            if ok_s {
                guard tree.set_node_label(ui_idx, s) else { return false; }
                has_label = true;
            }
        } else if k == "title" {
            if !has_label {
                let s, ok_s = json::as_string(c);
                if ok_s { guard tree.set_node_label(ui_idx, s) else { return false; } }
            }
        } else if k == "value" {
            match c.val {
                Str sv => { guard tree.set_node_value(ui_idx, sv.s) else { return false; } },
                Int iv => {
                    var buf: u8[>..] = [];
                    json::format_int(buf, iv.v);
                    let tspan, ok_t = tree.add_text(buf[..]);
                    guard ok_t else { return false; }
                    tree.nodes[ui_idx].value = tspan;
                    tree.nodes[ui_idx].num_value = iv.v;
                    tree.nodes[ui_idx].has_num_value = true;
                },
                Num nv => { guard tree.set_node_num_value(ui_idx, nv.v) else { return false; } },
                Bool bv => {
                    let bs = if bv.v { "true" } else { "false" };
                    guard tree.set_node_value(ui_idx, bs) else { return false; }
                },
                _ => {},
            }
        } else if k == "placeholder" {
            let s, ok_s = json::as_string(c);
            if ok_s { guard tree.set_node_placeholder(ui_idx, s) else { return false; } }
        } else if k == "action" {
            let s, ok_s = json::as_string(c);
            if ok_s { guard tree.set_node_action(ui_idx, s) else { return false; } }
        } else if k == "checked" {
            let b, ok_b = json::as_bool(c);
            if ok_b { tree.nodes[ui_idx].checked = b; }
        } else if k == "disabled" {
            let b, ok_b = json::as_bool(c);
            if ok_b { tree.nodes[ui_idx].disabled = b; }
        } else if k == "secret" {
            let b, ok_b = json::as_bool(c);
            if ok_b { tree.nodes[ui_idx].secret = b; }
        } else if k == "variant" {
            let s, ok_s = json::as_string(c);
            if ok_s {
                let vr, ok_v = ui_variant_from_str(s);
                guard ok_v else { return false; }
                tree.nodes[ui_idx].variant = vr;
            }
        } else if k == "min" {
            let v, ok_v = json::as_f64(c);
            if ok_v { tree.nodes[ui_idx].min_val = v; tree.nodes[ui_idx].has_min = true; }
        } else if k == "max" {
            let v, ok_v = json::as_f64(c);
            if ok_v { tree.nodes[ui_idx].max_val = v; tree.nodes[ui_idx].has_max = true; }
        } else if k == "step" {
            let v, ok_v = json::as_f64(c);
            if ok_v { tree.nodes[ui_idx].step_val = v; tree.nodes[ui_idx].has_step = true; }
        } else if k == "options" {
            match c.val {
                Arr => {
                    var oc = c.first;
                    while oc {
                        let os, ok_o = json::as_string(oc);
                        if ok_o && tree.nodes[ui_idx].option_count < UI_NODE_MAX_OPTIONS {
                            guard tree.add_node_option(ui_idx, os) else { return false; }
                        }
                        oc .= oc.next;
                    }
                },
                _ => {},
            }
        } else if k == "selected" {
            match c.val {
                Int iv => { tree.nodes[ui_idx].selected = iv.v; },
                Str sv => { ipc_set_text8(sel_buf, sel_len, sv.s); },
                _ => {},
            }
        } else if k == "children" {
            children_node .= c;
        }
        c .= c.next;
    }

    guard has_kind else { return false; }
    if sel_len > 0 && tree.nodes[ui_idx].selected < 0 {
        let sel_s = ipc_text(sel_buf, sel_len);
        let oc = tree.nodes[ui_idx].option_count as i64;
        for i in oc {
            if tree.node_option(ui_idx, i) == sel_s {
                tree.nodes[ui_idx].selected = i;
                break;
            }
        }
    }

    if children_node {
        match children_node.val {
            Arr => {
                var pending: UiParseWork[128] = [UiParseWork { .. }; 128];
                var pcnt:    i64              = 0;
                var ch = children_node.first;
                while ch {
                    guard depth + 1 < UI_MAX_DEPTH else { return false; }
                    let ch_idx = tree.add_node(ui_idx as! i16, UiNodeKind.Text);
                    guard ch_idx >= 0 && pcnt < 128 else { return false; }
                    pending[pcnt] = UiParseWork { jnode: ch, ui_idx: ch_idx, depth: depth + 1 };
                    pcnt += 1;
                    ch .= ch.next;
                }
                for rev in pcnt {
                    let i = pcnt - 1 - rev;
                    guard sp < 128 else { return false; }
                    stack[sp] = pending[i];
                    sp += 1;
                }
            },
            _ => { return false; },
        }
    }
    return true;
}

// Parses a declarative `UiNode` JSON object into `out` (`UiTree`).
// Accepts both `"kind"` and `"type"`, `"label"` and `"title"`, and string or numeric `"value"`.
//
// Example:
//     var tree = kometa_ipc::UiTree { .. };
//     assert(kometa_ipc::ui_tree_from_json("{\"kind\":\"text\",\"label\":\"Ready\"}", tree));
fn ui_tree_from_json(raw: const u8[:], out: UiTree&) -> bool {
    out = UiTree { .. };
    var committed = false;
    defer if !committed { out = UiTree { .. }; }

    var buf: u8[>..] = [];
    buf.append(raw);
    var doc:     json::Node[>..] = [];
    var decoded: u8[>..]         = [];
    let root, err = json::parse(buf[..], doc, decoded);
    guard root && err.len == 0 else { return false; }

    let root_idx = out.add_node(-1, UiNodeKind.Text);
    guard root_idx == 0 else { return false; }

    var stack: UiParseWork[128] = [UiParseWork { .. }; 128];
    stack[0] = UiParseWork { jnode: root, ui_idx: root_idx, depth: 0 };
    var sp: i64 = 1;
    while sp > 0 {
        sp -= 1;
        let w = stack[sp];
        guard ui_populate_node_from_json(out, w.ui_idx, w.jnode, w.depth, stack, sp) else {
            return false;
        }
    }
    committed = true;
    return true;
}

struct UiEmitFrame {
    idx:     i16  = -1,
    child:   i16  = -1,
    started: bool = false,
}

fn ui_emit_node_open(tree: const UiTree&, idx: i64, out: u8[>..]&) {
    let n .= tree.nodes[idx];
    out.push('{');
    json_kv_str(out, false, "kind", ui_node_kind_name(n.kind));
    let id = tree.node_id(idx);
    if id.len > 0 { json_kv_str(out, true, "id", id); }
    let lbl = tree.node_label(idx);
    if lbl.len > 0 { json_kv_str(out, true, "label", lbl); }
    if n.has_num_value {
        json_kv_num(out, true, "value", n.num_value);
    } else {
        let v = tree.node_value(idx);
        if v.len > 0 { json_kv_str(out, true, "value", v); }
    }
    let ph = tree.node_placeholder(idx);
    if ph.len > 0 { json_kv_str(out, true, "placeholder", ph); }
    let act = tree.node_action(idx);
    if act.len > 0 { json_kv_str(out, true, "action", act); }
    if n.checked || n.kind == UiNodeKind.Toggle { json_kv_bool(out, true, "checked", n.checked); }
    if n.disabled { json_kv_bool(out, true, "disabled", true); }
    if n.secret { json_kv_bool(out, true, "secret", true); }
    if n.variant != UiVariant.Default { json_kv_str(out, true, "variant", ui_variant_name(n.variant)); }
    if n.has_min { json_kv_num(out, true, "min", n.min_val); }
    if n.has_max { json_kv_num(out, true, "max", n.max_val); }
    if n.has_step { json_kv_num(out, true, "step", n.step_val); }
    let oc = n.option_count as i64;
    if oc > 0 {
        out.append(",\"options\":[");
        for i in oc {
            if i > 0 { out.push(','); }
            json::format_string(out, tree.node_option(idx, i));
        }
        out.push(']');
    }
    if n.selected >= 0 { json_kv_int(out, true, "selected", n.selected); }
}

// Serializes `tree` into a canonical declarative `UiNode` JSON object.
fn ui_tree_to_json(tree: const UiTree&, out: u8[>..]&) -> bool {
    out.clear();
    guard tree.root_idx >= 0 && tree.root_idx < tree.node_count else { return false; }

    var stack: UiEmitFrame[32] = [UiEmitFrame { .. }; 32];
    stack[0] = UiEmitFrame { idx: tree.root_idx, child: -1, started: false };
    var sp: i64 = 1;

    while sp > 0 {
        let top_i = sp - 1;
        let idx = stack[top_i].idx as i64;
        if !stack[top_i].started {
            ui_emit_node_open(tree, idx, out);
            let fc = tree.nodes[idx].first_child;
            if fc < 0 {
                out.push('}');
                sp -= 1;
            } else {
                out.append(",\"children\":[");
                stack[top_i].started = true;
                stack[top_i].child = fc;
                guard sp < UI_MAX_DEPTH else { return false; }
                stack[sp] = UiEmitFrame { idx: fc, child: -1, started: false };
                sp += 1;
            }
        } else {
            let nxt = tree.nodes[stack[top_i].child].next_sibling;
            if nxt >= 0 {
                out.push(',');
                stack[top_i].child = nxt;
                guard sp < UI_MAX_DEPTH else { return false; }
                stack[sp] = UiEmitFrame { idx: nxt, child: -1, started: false };
                sp += 1;
            } else {
                out.append("]}");
                sp -= 1;
            }
        }
    }
    return true;
}

// Inspects the `"type"` field of a `/ws/plugin` JSON message.
fn plugin_ws_msg_type(raw: const u8[:]) -> PluginWsMsgKind {
    var r = json::reader(raw);
    var scratch: u8[>..] = [];
    var kind = PluginWsMsgKind.Unknown;
    json::each_member(r) { key =>
        if key == "type" {
            let t = json::read_string(r, scratch);
            kind = if t == "plugin_hello" {
                PluginWsMsgKind.PluginHello
            } else if t == "plugin_state" {
                PluginWsMsgKind.PluginState
            } else if t == "plugin_queue" {
                PluginWsMsgKind.PluginQueue
            } else if t == "plugin_error" {
                PluginWsMsgKind.PluginError
            } else if t == "plugin_ui" {
                PluginWsMsgKind.PluginUi
            } else if t == "host_config" {
                PluginWsMsgKind.HostConfig
            } else if t == "host_command" {
                PluginWsMsgKind.HostCommand
            } else if t == "host_ui_action" {
                PluginWsMsgKind.HostUiAction
            } else if t == "host_shutdown" {
                PluginWsMsgKind.HostShutdown
            } else {
                PluginWsMsgKind.Unknown
            };
        } else {
            json::skip(r);
        }
    };
    guard json::finish(r) else { return PluginWsMsgKind.Unknown; }
    return kind;
}

// Serializes `PluginHelloMsg` as `/ws/plugin` `"plugin_hello"` JSON.
fn plugin_hello_to_json(msg: const PluginHelloMsg&, out: u8[>..]&) -> bool {
    out.clear();
    out.push('{');
    json_kv_str(out, false, "type", "plugin_hello");
    json_kv_str(out, true, "id", ipc_text(msg.id, msg.id_len));
    json_kv_int(out, true, "target_pid", msg.target_pid as! i64);
    json_kv_str(out, true, "audio_route_hint", ipc_text(msg.audio_route_hint, msg.route_hint_len));
    json_kv_str(out, true, "capture_device_id", ipc_text(msg.capture_device_id, msg.capture_dev_len));
    json_kv_str(out, true, "audio_badge", ipc_text(msg.audio_badge, msg.audio_badge_len));
    out.append(",\"policy\":{");
    json_kv_bool(out, false, "allow_dvr", msg.allow_dvr);
    json_kv_bool(out, true, "allow_record", msg.allow_record);
    json_kv_bool(out, true, "allow_restream", msg.allow_restream);
    json_kv_bool(out, true, "allow_crossfade", msg.allow_crossfade);
    json_kv_bool(out, true, "require_attribution", msg.require_attrib);
    out.append("}}");
    return true;
}

// Parses `/ws/plugin` `"plugin_hello"` JSON into `out`.
//
// Example:
//     var hello = kometa_ipc::PluginHelloMsg { .. };
//     assert(kometa_ipc::plugin_hello_from_json(raw, hello));
fn plugin_hello_from_json(raw: const u8[:], out: PluginHelloMsg&) -> bool {
    out = PluginHelloMsg { .. };
    var committed = false;
    defer if !committed { out = PluginHelloMsg { .. }; }

    var r = json::reader(raw);
    var scratch: u8[>..] = [];
    var type_ok = false;
    json::each_member(r) { key =>
        if key == "type" {
            type_ok = (json::read_string(r, scratch) == "plugin_hello");
        } else if key == "id" {
            ipc_set_text8(out.id, out.id_len, json::read_string(r, scratch));
        } else if key == "target_pid" {
            out.target_pid = max(0, json::read_int(r)) as! u64;
        } else if key == "audio_route_hint" {
            ipc_set_text8(out.audio_route_hint, out.route_hint_len, json::read_string(r, scratch));
        } else if key == "capture_device_id" {
            ipc_set_text8(out.capture_device_id, out.capture_dev_len, json::read_string(r, scratch));
        } else if key == "audio_badge" {
            ipc_set_text8(out.audio_badge, out.audio_badge_len, json::read_string(r, scratch));
        } else if key == "policy" {
            out.has_policy = true;
            json::each_member(r) { pkey =>
                if pkey == "allow_dvr" { out.allow_dvr = json::read_bool(r); }
                else if pkey == "allow_record" { out.allow_record = json::read_bool(r); }
                else if pkey == "allow_restream" { out.allow_restream = json::read_bool(r); }
                else if pkey == "allow_crossfade" { out.allow_crossfade = json::read_bool(r); }
                else if pkey == "require_attribution" { out.require_attrib = json::read_bool(r); }
                else { json::skip(r); }
            };
        } else {
            json::skip(r);
        }
    };
    guard json::finish(r) && type_ok && out.id_len > 0 else { return false; }
    committed = true;
    return true;
}

// Serializes `PluginStateMsg` as `/ws/plugin` `"plugin_state"` JSON.
fn plugin_state_to_json(msg: const PluginStateMsg&, out: u8[>..]&) -> bool {
    out.clear();
    out.push('{');
    json_kv_str(out, false, "type", "plugin_state");
    if msg.id_len > 0 { json_kv_str(out, true, "id", ipc_text(msg.id, msg.id_len)); }
    json_kv_bool(out, true, "connected", msg.connected);
    json_kv_bool(out, true, "logged_in", msg.logged_in);
    json_kv_bool(out, true, "is_active", msg.is_active);
    json_kv_str(out, true, "device_name", ipc_text(msg.device_name, msg.device_name_len));
    json_kv_str(out, true, "status", plugin_status_name(msg.status));
    json_kv_str(out, true, "title", ipc_text(msg.title, msg.title_len));
    json_kv_str(out, true, "artist", ipc_text(msg.artist, msg.artist_len));
    json_kv_str(out, true, "album", ipc_text(msg.album, msg.album_len));
    json_kv_str(out, true, "track_uri", ipc_text(msg.track_uri, msg.track_uri_len));
    json_kv_str(out, true, "external_url", ipc_text(msg.external_url, msg.external_url_len));
    json_kv_str(out, true, "cover_url", ipc_text(msg.cover_url, msg.cover_url_len));
    json_kv_int(out, true, "duration_ms", msg.duration_ms as! i64);
    json_kv_int(out, true, "position_ms", msg.position_ms as! i64);
    json_kv_int(out, true, "timestamp_ms", msg.timestamp_ms as! i64);
    json_kv_num(out, true, "speed", msg.speed);
    json_kv_int(out, true, "volume", msg.volume);
    json_kv_bool(out, true, "shuffle", msg.shuffle);
    json_kv_str(out, true, "repeat", plugin_repeat_name(msg.repeat));
    json_kv_int(out, true, "available_actions", msg.available_actions);
    json_kv_str(out, true, "audio_badge", ipc_text(msg.audio_badge, msg.audio_badge_len));
    json_kv_str(out, true, "notice", ipc_text(msg.notice, msg.notice_len));
    out.push('}');
    return true;
}

// Parses `/ws/plugin` `"plugin_state"` JSON into `out`.
// Tolerates `status` as string (`"idle"|"stopped"`, `"playing"`, `"paused"`, `"buffering"`) or `0..3`,
// `repeat` as string or `0..2`, and `available_actions` / `actions_mask` as bitmask or string array.
//
// Example:
//     var st = kometa_ipc::PluginStateMsg { .. };
//     assert(kometa_ipc::plugin_state_from_json(raw, st));
fn plugin_state_from_json(raw: const u8[:], out: PluginStateMsg&) -> bool {
    out = PluginStateMsg { .. };
    var committed = false;
    defer if !committed { out = PluginStateMsg { .. }; }

    var r = json::reader(raw);
    var scratch: u8[>..] = [];
    var type_ok = false;
    var bad_enum = false;
    json::each_member(r) { key =>
        if key == "type" {
            type_ok = (json::read_string(r, scratch) == "plugin_state");
        } else if key == "id" {
            ipc_set_text8(out.id, out.id_len, json::read_string(r, scratch));
        } else if key == "connected" {
            out.connected = json::read_bool(r);
        } else if key == "logged_in" {
            out.logged_in = json::read_bool(r);
        } else if key == "is_active" {
            out.is_active = json::read_bool(r);
        } else if key == "device_name" {
            ipc_set_text8(out.device_name, out.device_name_len, json::read_string(r, scratch));
        } else if key == "status" {
            if json::peek(r) == '"' {
                let st, ok_s = plugin_status_from_str(json::read_string(r, scratch));
                if ok_s { out.status = st; } else { bad_enum = true; }
            } else {
                let iv = json::read_int(r);
                if iv >= 0 && iv <= 3 { out.status = iv as! u8; } else { bad_enum = true; }
            }
        } else if key == "title" {
            ipc_set_text8(out.title, out.title_len, json::read_string(r, scratch));
        } else if key == "artist" {
            ipc_set_text8(out.artist, out.artist_len, json::read_string(r, scratch));
        } else if key == "album" {
            ipc_set_text8(out.album, out.album_len, json::read_string(r, scratch));
        } else if key == "track_uri" {
            ipc_set_text16(out.track_uri, out.track_uri_len, json::read_string(r, scratch));
        } else if key == "external_url" {
            let u = json::read_string(r, scratch);
            if is_safe_https_url(u) { ipc_set_text8(out.external_url, out.external_url_len, u); }
        } else if key == "cover_url" {
            let u = json::read_string(r, scratch);
            if is_safe_https_url(u) { ipc_set_text8(out.cover_url, out.cover_url_len, u); }
        } else if key == "duration_ms" {
            out.duration_ms = max(0, json::read_int(r)) as! u64;
        } else if key == "position_ms" {
            out.position_ms = max(0, json::read_int(r)) as! u64;
        } else if key == "timestamp_ms" {
            out.timestamp_ms = max(0, json::read_int(r)) as! u64;
        } else if key == "speed" {
            out.speed = json::read_number(r) as! f32;
        } else if key == "volume" {
            out.volume = clamp(json::read_int(r), 0, 100) as! u8;
        } else if key == "shuffle" {
            out.shuffle = json::read_bool(r);
        } else if key == "repeat" {
            if json::peek(r) == '"' {
                let rp, ok_r = plugin_repeat_from_str(json::read_string(r, scratch));
                if ok_r { out.repeat = rp; } else { bad_enum = true; }
            } else {
                let iv = json::read_int(r);
                if iv >= 0 && iv <= 2 { out.repeat = iv as! u8; } else { bad_enum = true; }
            }
        } else if key == "available_actions" || key == "actions_mask" {
            let pk = json::peek(r);
            if pk == '[' {
                var mask: u16 = 0;
                json::each_element(r) {
                    mask |= action_bit_for_name(json::read_string(r, scratch));
                };
                out.available_actions = mask;
            } else if pk == '{' {
                var mask: u16 = 0;
                json::each_member(r) { akey =>
                    if json::read_bool(r) {
                        mask |= action_bit_for_name(akey);
                    }
                };
                out.available_actions = mask;
            } else {
                out.available_actions = clamp(json::read_int(r), 0, 65535) as! u16;
            }
        } else if key == "audio_badge" {
            ipc_set_text8(out.audio_badge, out.audio_badge_len, json::read_string(r, scratch));
        } else if key == "notice" {
            ipc_set_text8(out.notice, out.notice_len, json::read_string(r, scratch));
        } else {
            json::skip(r);
        }
    };
    guard json::finish(r) && type_ok && !bad_enum else { return false; }
    committed = true;
    return true;
}

fn queue_source_name(src: u8) -> const u8[:] {
    if src == PLUGIN_QUEUE_SRC_QUEUE { return "queue"; }
    if src == PLUGIN_QUEUE_SRC_AUTOPLAY { return "autoplay"; }
    return "context";
}

fn queue_source_from_str(s: const u8[:]) -> u8 {
    if s == "queue" { return PLUGIN_QUEUE_SRC_QUEUE; }
    if s == "autoplay" { return PLUGIN_QUEUE_SRC_AUTOPLAY; }
    return PLUGIN_QUEUE_SRC_CONTEXT;
}

fn wire_write_plugin_queue_entry(e: const PluginQueueEntry&, out: u8[>..]&) {
    out.push('{');
    json_kv_str(out, false, "uri", ipc_text(e.uri, e.uri_len));
    json_kv_str(out, true, "title", ipc_text(e.title, e.title_len));
    json_kv_str(out, true, "artist", ipc_text(e.artist, e.artist_len));
    json_kv_str(out, true, "album", ipc_text(e.album, e.album_len));
    json_kv_int(out, true, "duration_ms", e.duration_ms as! i64);
    json_kv_str(out, true, "source", queue_source_name(e.source));
    out.push('}');
}

fn wire_read_plugin_queue_entry(r: json::Reader&, scratch: u8[>..]&) -> PluginQueueEntry {
    var e = PluginQueueEntry { .. };
    json::each_member(r) { key =>
        if key == "uri" { ipc_set_text8(e.uri, e.uri_len, json::read_string(r, scratch)); }
        else if key == "title" { ipc_set_text8(e.title, e.title_len, json::read_string(r, scratch)); }
        else if key == "artist" { ipc_set_text8(e.artist, e.artist_len, json::read_string(r, scratch)); }
        else if key == "album" { ipc_set_text8(e.album, e.album_len, json::read_string(r, scratch)); }
        else if key == "duration_ms" { e.duration_ms = max(0, json::read_int(r)) as! u64; }
        else if key == "source" { e.source = queue_source_from_str(json::read_string(r, scratch)); }
        else { json::skip(r); }
    };
    return e;
}

// Serializes `PluginQueueMsg` as `/ws/plugin` `"plugin_queue"` JSON.
fn plugin_queue_to_json(msg: const PluginQueueMsg&, out: u8[>..]&) -> bool {
    out.clear();
    out.push('{');
    json_kv_str(out, false, "type", "plugin_queue");
    if msg.id_len > 0 { json_kv_str(out, true, "id", ipc_text(msg.id, msg.id_len)); }
    out.append(",\"previous\":[");
    let np = clamp(msg.prev_count as i64, 0, PLUGIN_QUEUE_PREV_CAP);
    for i in np {
        if i > 0 { out.push(','); }
        wire_write_plugin_queue_entry(msg.previous[i], out);
    }
    out.append("],\"upcoming\":[");
    let nu = clamp(msg.upcoming_count as i64, 0, PLUGIN_QUEUE_UPCOMING_CAP);
    for i in nu {
        if i > 0 { out.push(','); }
        wire_write_plugin_queue_entry(msg.upcoming[i], out);
    }
    out.append("]}");
    return true;
}

// Parses `/ws/plugin` `"plugin_queue"` JSON into `out` (capped at 10 previous + 50 upcoming).
fn plugin_queue_from_json(raw: const u8[:], out: PluginQueueMsg&) -> bool {
    out = PluginQueueMsg { .. };
    var committed = false;
    defer if !committed { out = PluginQueueMsg { .. }; }

    var r = json::reader(raw);
    var scratch: u8[>..] = [];
    var type_ok = false;
    json::each_member(r) { key =>
        if key == "type" {
            type_ok = (json::read_string(r, scratch) == "plugin_queue");
        } else if key == "id" {
            ipc_set_text8(out.id, out.id_len, json::read_string(r, scratch));
        } else if key == "previous" {
            json::each_element(r) {
                let e = wire_read_plugin_queue_entry(r, scratch);
                let idx = out.prev_count as i64;
                if idx < PLUGIN_QUEUE_PREV_CAP {
                    out.previous[idx] = e;
                    out.prev_count = (idx + 1) as! u8;
                }
            };
        } else if key == "upcoming" {
            json::each_element(r) {
                let e = wire_read_plugin_queue_entry(r, scratch);
                let idx = out.upcoming_count as i64;
                if idx < PLUGIN_QUEUE_UPCOMING_CAP {
                    out.upcoming[idx] = e;
                    out.upcoming_count = (idx + 1) as! u8;
                }
            };
        } else {
            json::skip(r);
        }
    };
    guard json::finish(r) && type_ok else { return false; }
    committed = true;
    return true;
}

// Serializes `PluginErrorMsg` as `/ws/plugin` `"plugin_error"` JSON.
fn plugin_error_to_json(msg: const PluginErrorMsg&, out: u8[>..]&) -> bool {
    out.clear();
    out.push('{');
    json_kv_str(out, false, "type", "plugin_error");
    if msg.id_len > 0 { json_kv_str(out, true, "id", ipc_text(msg.id, msg.id_len)); }
    json_kv_str(out, true, "code", ipc_text(msg.code, msg.code_len));
    json_kv_str(out, true, "message", ipc_text(msg.message, msg.message_len));
    json_kv_str(out, true, "action_url", ipc_text(msg.action_url, msg.action_url_len));
    out.push('}');
    return true;
}

// Parses `/ws/plugin` `"plugin_error"` JSON into `out`. Rejects non-`https://` `action_url`.
fn plugin_error_from_json(raw: const u8[:], out: PluginErrorMsg&) -> bool {
    out = PluginErrorMsg { .. };
    var committed = false;
    defer if !committed { out = PluginErrorMsg { .. }; }

    var r = json::reader(raw);
    var scratch: u8[>..] = [];
    var type_ok = false;
    var bad_url = false;
    json::each_member(r) { key =>
        if key == "type" {
            type_ok = (json::read_string(r, scratch) == "plugin_error");
        } else if key == "id" {
            ipc_set_text8(out.id, out.id_len, json::read_string(r, scratch));
        } else if key == "code" {
            ipc_set_text8(out.code, out.code_len, json::read_string(r, scratch));
        } else if key == "message" {
            ipc_set_text8(out.message, out.message_len, json::read_string(r, scratch));
        } else if key == "action_url" {
            let u = json::read_string(r, scratch);
            if u.len > 0 {
                if is_safe_https_url(u) {
                    ipc_set_text8(out.action_url, out.action_url_len, u);
                } else {
                    bad_url = true;
                }
            }
        } else {
            json::skip(r);
        }
    };
    guard json::finish(r) && type_ok && !bad_url else { return false; }
    committed = true;
    return true;
}

// Serializes `plugin_ui` envelope `{"type":"plugin_ui","id":"...","revision":...,"root":<UiNode>}`.
fn plugin_ui_to_json(id: const u8[:], revision: u64, tree: const UiTree&, out: u8[>..]&) -> bool {
    out.clear();
    out.push('{');
    json_kv_str(out, false, "type", "plugin_ui");
    json_kv_str(out, true, "id", id);
    json_kv_int(out, true, "revision", revision as! i64);
    out.append(",\"root\":");
    var root_json: u8[>..] = [];
    guard ui_tree_to_json(tree, root_json) else { return false; }
    out.append(root_json[..]);
    out.push('}');
    return true;
}

// Parses `/ws/plugin` `"plugin_ui"` JSON into `out_id`, `out_rev`, and `out_tree`.
fn plugin_ui_from_json(raw: const u8[:], out_id: u8[>..]&, out_rev: u64&, out_tree: UiTree&) -> bool {
    out_id.clear();
    out_rev = 0;
    out_tree = UiTree { .. };
    var committed = false;
    defer if !committed {
        out_id.clear();
        out_rev = 0;
        out_tree = UiTree { .. };
    }

    var buf: u8[>..] = [];
    buf.append(raw);
    var doc:     json::Node[>..] = [];
    var decoded: u8[>..]         = [];
    let doc_root, err = json::parse(buf[..], doc, decoded);
    guard doc_root && err.len == 0 else { return false; }
    match doc_root.val {
        Obj => {},
        _ => { return false; },
    }

    let t_str, ok_t = json::as_string(json::member(doc_root, "type"));
    guard ok_t && t_str == "plugin_ui" else { return false; }
    let id_str, ok_id = json::as_string(json::member(doc_root, "id"));
    if ok_id { out_id.append(id_str); }
    let rev_i, ok_r = json::as_i64(json::member(doc_root, "revision"));
    if ok_r { out_rev = max(0, rev_i) as! u64; }

    let ui_root_node = json::member(doc_root, "root");
    guard ui_root_node else { return false; }
    let ridx = out_tree.add_node(-1, UiNodeKind.Text);
    guard ridx == 0 else { return false; }

    var stack: UiParseWork[128] = [UiParseWork { .. }; 128];
    stack[0] = UiParseWork { jnode: ui_root_node, ui_idx: ridx, depth: 0 };
    var sp: i64 = 1;
    while sp > 0 {
        sp -= 1;
        let w = stack[sp];
        guard ui_populate_node_from_json(out_tree, w.ui_idx, w.jnode, w.depth, stack, sp) else {
            return false;
        }
    }
    committed = true;
    return true;
}

// Validates a `"plugin_ui"` JSON frame, populates `out_tree`, and packs `PluginUiTreeJson` for `qput`.
fn plugin_ui_to_msg(raw: const u8[:], out_msg: PluginUiTreeJson&, out_tree: UiTree&) -> bool {
    out_msg = PluginUiTreeJson { .. };
    var committed = false;
    defer if !committed { out_msg = PluginUiTreeJson { .. }; }
    var id_buf: u8[>..] = [];
    guard plugin_ui_from_json(raw, id_buf, out_msg.revision, out_tree) else { return false; }
    var canon: u8[>..] = [];
    guard plugin_ui_to_json(id_buf[..], out_msg.revision, out_tree, canon) else { return false; }
    guard canon.len <= out_msg.data.len else { return false; }
    ipc_set_text8(out_msg.id, out_msg.id_len, id_buf[..]);
    ipc_set_text16(out_msg.data, out_msg.len, canon[..]);
    committed = true;
    return true;
}

// Serializes `HostConfigMsg` as `/ws/plugin` `"host_config"` JSON.
fn host_config_to_json(cfg: const HostConfigMsg&, out: u8[>..]&) -> bool {
    out.clear();
    out.push('{');
    json_kv_str(out, false, "type", "host_config");
    json_kv_str(out, true, "id", ipc_text(cfg.id, cfg.id_len));
    json_kv_str(out, true, "data_dir", ipc_text(cfg.data_dir, cfg.data_dir_len));
    json_kv_str(out, true, "output_device_id", ipc_text(cfg.output_device_id, cfg.output_device_id_len));
    out.append(",\"settings\":{");
    let sc = clamp(cfg.setting_count, 0, 16);
    for i in sc {
        if i > 0 { out.push(','); }
        let s .= cfg.settings[i];
        json::format_key(out, ipc_text(s.key, s.key_len));
        match s.kind {
            Str => { json::format_string(out, ipc_text(s.str_val, s.str_len)); },
            Bool => { json::format_bool(out, s.bool_val); },
            Int => { json::format_int(out, s.int_val); },
            Num => { json::format_number(out, s.num_val); },
        }
    }
    out.append("}}");
    return true;
}

// Parses `/ws/plugin` `"host_config"` JSON into `out`.
fn host_config_from_json(raw: const u8[:], out: HostConfigMsg&) -> bool {
    out = HostConfigMsg { .. };
    var committed = false;
    defer if !committed { out = HostConfigMsg { .. }; }

    var r = json::reader(raw);
    var scratch: u8[>..] = [];
    var type_ok = false;
    json::each_member(r) { key =>
        if key == "type" {
            type_ok = (json::read_string(r, scratch) == "host_config");
        } else if key == "id" {
            ipc_set_text8(out.id, out.id_len, json::read_string(r, scratch));
        } else if key == "data_dir" {
            ipc_set_text16(out.data_dir, out.data_dir_len, json::read_string(r, scratch));
        } else if key == "output_device_id" {
            ipc_set_text8(out.output_device_id, out.output_device_id_len, json::read_string(r, scratch));
        } else if key == "settings" {
            json::each_member(r) { skey =>
                var ent = HostConfigSetting { .. };
                ipc_set_text8(ent.key, ent.key_len, skey);
                let ch = json::peek(r);
                var keep = true;
                if ch == '"' {
                    ent.kind = HostSettingValKind.Str;
                    ipc_set_text16(ent.str_val, ent.str_len, json::read_string(r, scratch));
                } else if ch == 't' || ch == 'f' {
                    ent.kind = HostSettingValKind.Bool;
                    ent.bool_val = json::read_bool(r);
                } else if ch == '-' || (ch >= '0' && ch <= '9') {
                    let fv = json::read_number(r);
                    if fv >= -9007199254740992.0 && fv <= 9007199254740992.0 {
                        let iv = fv as! i64;
                        if (iv as f64) == fv {
                            ent.kind = HostSettingValKind.Int;
                            ent.int_val = iv;
                        } else {
                            ent.kind = HostSettingValKind.Num;
                            ent.num_val = fv;
                        }
                    } else {
                        ent.kind = HostSettingValKind.Num;
                        ent.num_val = fv;
                    }
                } else {
                    json::skip(r);
                    keep = false;
                }
                if keep && ent.key_len > 0 && out.setting_count < 16 {
                    out.settings[out.setting_count] = ent;
                    out.setting_count += 1;
                }
            };
        } else {
            json::skip(r);
        }
    };
    guard json::finish(r) && type_ok else { return false; }
    committed = true;
    return true;
}

fn host_command_name(k: HostCommandKind) -> const u8[:] {
    return match k {
        Play => "play",
        Pause => "pause",
        Toggle => "toggle",
        Next => "next",
        Prev => "prev",
        Seek => "seek",
        SetVolume => "set_volume",
        SetShuffle => "set_shuffle",
        SetRepeat => "set_repeat",
        PlayQueueIdx => "play_queue_idx",
        Activate => "activate",
        Deactivate => "deactivate",
        Restart => "restart",
    };
}

fn host_command_from_str(s: const u8[:]) -> HostCommandKind, bool {
    if s == "play" { return HostCommandKind.Play, true; }
    if s == "pause" { return HostCommandKind.Pause, true; }
    if s == "toggle" { return HostCommandKind.Toggle, true; }
    if s == "next" { return HostCommandKind.Next, true; }
    if s == "prev" { return HostCommandKind.Prev, true; }
    if s == "seek" { return HostCommandKind.Seek, true; }
    if s == "set_volume" { return HostCommandKind.SetVolume, true; }
    if s == "set_shuffle" { return HostCommandKind.SetShuffle, true; }
    if s == "set_repeat" { return HostCommandKind.SetRepeat, true; }
    if s == "play_queue_idx" { return HostCommandKind.PlayQueueIdx, true; }
    if s == "activate" { return HostCommandKind.Activate, true; }
    if s == "deactivate" { return HostCommandKind.Deactivate, true; }
    if s == "restart" { return HostCommandKind.Restart, true; }
    return HostCommandKind.Play, false;
}

// Serializes `HostCommandMsg` as `/ws/plugin` `"host_command"` JSON,
// emitting both `"mode"`/`"repeat_mode"` and `"index"`/`"queue_idx"` per schema lock.
fn host_command_to_json(cmd: const HostCommandMsg&, out: u8[>..]&) -> bool {
    out.clear();
    out.push('{');
    json_kv_str(out, false, "type", "host_command");
    json_kv_str(out, true, "command", host_command_name(cmd.command));
    json_kv_int(out, true, "position_ms", cmd.position_ms as! i64);
    json_kv_int(out, true, "volume", cmd.volume);
    json_kv_bool(out, true, "enabled", cmd.enabled);
    let mname = plugin_repeat_name(cmd.mode);
    json_kv_str(out, true, "mode", mname);
    json_kv_str(out, true, "repeat_mode", mname);
    json_kv_int(out, true, "index", cmd.index);
    json_kv_int(out, true, "queue_idx", cmd.index);
    if cmd.uri_len > 0 { json_kv_str(out, true, "uri", ipc_text(cmd.uri, cmd.uri_len)); }
    out.push('}');
    return true;
}

// Parses `/ws/plugin` `"host_command"` JSON into `out` (accepting `"command"`/`"cmd"`,
// `"mode"`/`"repeat_mode"`, and `"index"`/`"queue_idx"` aliases).
fn host_command_from_json(raw: const u8[:], out: HostCommandMsg&) -> bool {
    out = HostCommandMsg { .. };
    var committed = false;
    defer if !committed { out = HostCommandMsg { .. }; }

    var r = json::reader(raw);
    var scratch: u8[>..] = [];
    var type_ok = false;
    var has_cmd = false;
    var bad_mode = false;
    json::each_member(r) { key =>
        if key == "type" {
            type_ok = (json::read_string(r, scratch) == "host_command");
        } else if key == "command" || key == "cmd" {
            let ck, ok_c = host_command_from_str(json::read_string(r, scratch));
            if ok_c {
                out.command = ck;
                has_cmd = true;
            }
        } else if key == "position_ms" {
            out.position_ms = max(0, json::read_int(r)) as! u64;
        } else if key == "volume" {
            out.volume = clamp(json::read_int(r), 0, 100) as! u8;
        } else if key == "enabled" {
            out.enabled = json::read_bool(r);
        } else if key == "mode" || key == "repeat_mode" {
            if json::peek(r) == '"' {
                let rp, ok_r = plugin_repeat_from_str(json::read_string(r, scratch));
                if ok_r { out.mode = rp; } else { bad_mode = true; }
            } else {
                let iv = json::read_int(r);
                if iv >= 0 && iv <= 2 { out.mode = iv as! u8; } else { bad_mode = true; }
            }
        } else if key == "index" || key == "queue_idx" {
            out.index = json::read_int(r);
        } else if key == "uri" {
            ipc_set_text16(out.uri, out.uri_len, json::read_string(r, scratch));
        } else {
            json::skip(r);
        }
    };
    guard json::finish(r) && type_ok && has_cmd && !bad_mode else { return false; }
    committed = true;
    return true;
}

// Serializes `HostUiActionMsg` as `/ws/plugin` `"host_ui_action"` JSON.
fn host_ui_action_to_json(msg: const HostUiActionMsg&, out: u8[>..]&) -> bool {
    out.clear();
    out.push('{');
    json_kv_str(out, false, "type", "host_ui_action");
    json_kv_str(out, true, "id", ipc_text(msg.id, msg.id_len));
    json_kv_str(out, true, "action", ipc_text(msg.action, msg.action_len));
    json_kv_str(out, true, "value", ipc_text(msg.value, msg.value_len));
    out.push('}');
    return true;
}

// Parses `/ws/plugin` `"host_ui_action"` JSON into `out`.
fn host_ui_action_from_json(raw: const u8[:], out: HostUiActionMsg&) -> bool {
    out = HostUiActionMsg { .. };
    var committed = false;
    defer if !committed { out = HostUiActionMsg { .. }; }

    var r = json::reader(raw);
    var scratch: u8[>..] = [];
    var type_ok = false;
    json::each_member(r) { key =>
        if key == "type" {
            type_ok = (json::read_string(r, scratch) == "host_ui_action");
        } else if key == "id" {
            ipc_set_text8(out.id, out.id_len, json::read_string(r, scratch));
        } else if key == "action" {
            ipc_set_text8(out.action, out.action_len, json::read_string(r, scratch));
        } else if key == "value" {
            ipc_set_text16(out.value, out.value_len, json::read_string(r, scratch));
        } else {
            json::skip(r);
        }
    };
    guard json::finish(r) && type_ok && out.id_len > 0 else { return false; }
    committed = true;
    return true;
}

// Serializes `/ws/plugin` `"host_shutdown"` JSON.
fn host_shutdown_to_json(reason: const u8[:], out: u8[>..]&) -> bool {
    out.clear();
    out.push('{');
    json_kv_str(out, false, "type", "host_shutdown");
    json_kv_str(out, true, "reason", reason);
    out.push('}');
    return true;
}

// Parses `/ws/plugin` `"host_shutdown"` JSON into `out_reason`.
fn host_shutdown_from_json(raw: const u8[:], out_reason: u8[>..]&) -> bool {
    out_reason.clear();
    var r = json::reader(raw);
    var scratch: u8[>..] = [];
    var type_ok = false;
    json::each_member(r) { key =>
        if key == "type" {
            type_ok = (json::read_string(r, scratch) == "host_shutdown");
        } else if key == "reason" {
            out_reason.clear();
            out_reason.append(json::read_string(r, scratch));
        } else {
            json::skip(r);
        }
    };
    guard json::finish(r) && type_ok else {
        out_reason.clear();
        return false;
    }
    return true;
}
