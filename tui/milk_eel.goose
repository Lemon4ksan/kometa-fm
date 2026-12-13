// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure-Goose EEL2 bytecode compiler and zero-allocation stack VM for MilkDrop 1.x equations.
namespace kometa_tui;

import std;
import kometa from "..";

const EEL_MAX_OPS:         i64 = 512;
const EEL_MAX_CONSTS:      i64 = 128;
const EEL_MAX_VARS:        i64 = 64;
const EEL_VM_STACK_MAX:    i64 = 64;
const EEL_FIXED_VAR_COUNT: i64 = 34;

const EEL_VAR_TIME:     i64 = 0;
const EEL_VAR_FRAME:    i64 = 1;
const EEL_VAR_FPS:      i64 = 2;
const EEL_VAR_BASS:     i64 = 3;
const EEL_VAR_MID:      i64 = 4;
const EEL_VAR_TREB:     i64 = 5;
const EEL_VAR_BASS_ATT: i64 = 6;
const EEL_VAR_MID_ATT:  i64 = 7;
const EEL_VAR_TREB_ATT: i64 = 8;
const EEL_VAR_X:        i64 = 9;
const EEL_VAR_Y:        i64 = 10;
const EEL_VAR_RAD:      i64 = 11;
const EEL_VAR_ANG:      i64 = 12;
const EEL_VAR_ZOOM:     i64 = 13;
const EEL_VAR_ROT:      i64 = 14;
const EEL_VAR_CX:       i64 = 15;
const EEL_VAR_CY:       i64 = 16;
const EEL_VAR_DX:       i64 = 17;
const EEL_VAR_DY:       i64 = 18;
const EEL_VAR_WARP:     i64 = 19;
const EEL_VAR_SX:       i64 = 20;
const EEL_VAR_SY:       i64 = 21;
const EEL_VAR_WAVE_R:   i64 = 22;
const EEL_VAR_WAVE_G:   i64 = 23;
const EEL_VAR_WAVE_B:   i64 = 24;
const EEL_VAR_WAVE_A:   i64 = 25;
const EEL_VAR_Q1:       i64 = 26;
const EEL_VAR_Q2:       i64 = 27;
const EEL_VAR_Q3:       i64 = 28;
const EEL_VAR_Q4:       i64 = 29;
const EEL_VAR_Q5:       i64 = 30;
const EEL_VAR_Q6:       i64 = 31;
const EEL_VAR_Q7:       i64 = 32;
const EEL_VAR_Q8:       i64 = 33;

const EEL_OP_CONST: u8 = 1;
const EEL_OP_LOAD:  u8 = 2;
const EEL_OP_STORE: u8 = 3;
const EEL_OP_POP:   u8 = 4;
const EEL_OP_NEG:   u8 = 5;
const EEL_OP_BNOT:  u8 = 6;
const EEL_OP_ADD:   u8 = 7;
const EEL_OP_SUB:   u8 = 8;
const EEL_OP_MUL:   u8 = 9;
const EEL_OP_DIV:   u8 = 10;
const EEL_OP_MOD:   u8 = 11;
const EEL_OP_POW:   u8 = 12;
const EEL_OP_EQ:    u8 = 13;
const EEL_OP_NE:    u8 = 14;
const EEL_OP_LT:    u8 = 15;
const EEL_OP_LE:    u8 = 16;
const EEL_OP_GT:    u8 = 17;
const EEL_OP_GE:    u8 = 18;
const EEL_OP_BAND:  u8 = 19;
const EEL_OP_BOR:   u8 = 20;
const EEL_OP_JZ:    u8 = 21;
const EEL_OP_JMP:   u8 = 22;
const EEL_OP_CALL1: u8 = 23;
const EEL_OP_CALL2: u8 = 24;
const EEL_OP_CALL3: u8 = 25;

const EEL_FN_SIN:   u8 = 1;
const EEL_FN_COS:   u8 = 2;
const EEL_FN_TAN:   u8 = 3;
const EEL_FN_ASIN:  u8 = 4;
const EEL_FN_ACOS:  u8 = 5;
const EEL_FN_ATAN:  u8 = 6;
const EEL_FN_SQRT:  u8 = 7;
const EEL_FN_EXP:   u8 = 8;
const EEL_FN_LOG:   u8 = 9;
const EEL_FN_LOG10: u8 = 10;
const EEL_FN_ABS:   u8 = 11;
const EEL_FN_BNOT:  u8 = 12;
const EEL_FN_RAND:  u8 = 13;
const EEL_FN_INT:   u8 = 14;
const EEL_FN_FLOOR: u8 = 15;
const EEL_FN_CEIL:  u8 = 16;
const EEL_FN_SQR:   u8 = 17;
const EEL_FN_SIGN:  u8 = 18;

const EEL_FN_ATAN2:   u8 = 20;
const EEL_FN_POW:     u8 = 21;
const EEL_FN_MIN:     u8 = 22;
const EEL_FN_MAX:     u8 = 23;
const EEL_FN_EQUAL:   u8 = 24;
const EEL_FN_ABOVE:   u8 = 25;
const EEL_FN_BELOW:   u8 = 26;
const EEL_FN_BAND:    u8 = 27;
const EEL_FN_BOR:     u8 = 28;
const EEL_FN_SIGMOID: u8 = 29;
const EEL_FN_CLAMP:   u8 = 30;

struct EelOp {
    op:  u8  = 0,
    aux: u8  = 0,
    idx: i16 = 0,
}

struct EelSymTab {
    names: u8[20][64] = [[0; 20]; 64],
    lens:  u8[64]     = [0; 64],
    count: i64        = 0,
}

struct EelProgram {
    ops:         EelOp[512] = [EelOp { .. }; 512],
    op_count:    i64        = 0,
    consts:      f64[128]   = [0.0; 128],
    const_count: i64        = 0,
    compiled:    bool       = false,
}

inline fn eel_lower(b: u8) -> u8 {
    return if b >= 'A' && b <= 'Z' { b + 32 } else { b };
}

inline fn eel_finite(x: f64) -> f64 {
    return if kometa_dsp::dsp_is_finite(x) { x } else { 0.0 };
}

fn eel_eq_ci(a: const u8[:], b: const u8[:]) -> bool {
    guard a.len == b.len else { return false; }
    for i in a.len {
        if eel_lower(a[i]) != eel_lower(b[i]) { return false; }
    }
    return true;
}

fn eel_sym_seed_one(sym: EelSymTab&, idx: i64, name: const u8[:]) {
    let n = min(name.len, 20);
    for i in n { sym.names[idx][i] = eel_lower(name[i]); }
    sym.lens[idx] = n as! u8;
}

fn eel_sym_init(sym: EelSymTab&) {
    sym.count = EEL_FIXED_VAR_COUNT;
    let names: const u8[:][34] = [
        "time", "frame", "fps", "bass", "mid", "treb",
        "bass_att", "mid_att", "treb_att", "x", "y", "rad", "ang",
        "zoom", "rot", "cx", "cy", "dx", "dy", "warp", "sx", "sy",
        "wave_r", "wave_g", "wave_b", "wave_a",
        "q1", "q2", "q3", "q4", "q5", "q6", "q7", "q8",
    ];
    for i in EEL_FIXED_VAR_COUNT {
        eel_sym_seed_one(sym, i, names[i]);
    }
}

fn eel_sym_find(sym: const EelSymTab&, name: const u8[:]) -> i64 {
    guard name.len > 0 && name.len <= 20 else { return -1; }
    let cnt = clamp(sym.count, 0, EEL_MAX_VARS);
    for i in cnt {
        let sl = sym.names[i][..(sym.lens[i] as i64)];
        if eel_eq_ci(sl, name) { return i; }
    }
    return -1;
}

fn eel_sym_intern(sym: EelSymTab&, name: const u8[:]) -> i64 {
    if sym.count < EEL_FIXED_VAR_COUNT { eel_sym_init(sym); }
    let existing = eel_sym_find(sym, name);
    if existing >= 0 { return existing; }
    guard sym.count < EEL_MAX_VARS && name.len > 0 && name.len <= 20 else { return -1; }
    let idx = sym.count;
    eel_sym_seed_one(sym, idx, name);
    sym.count += 1;
    return idx;
}

const EEL_TOK_EOF:    u8 = 0;
const EEL_TOK_NUM:    u8 = 1;
const EEL_TOK_IDENT:  u8 = 2;
const EEL_TOK_SEMI:   u8 = 3;
const EEL_TOK_COMMA:  u8 = 4;
const EEL_TOK_LPAREN: u8 = 5;
const EEL_TOK_RPAREN: u8 = 6;
const EEL_TOK_ASSIGN: u8 = 7;
const EEL_TOK_ADDEQ:  u8 = 8;
const EEL_TOK_SUBEQ:  u8 = 9;
const EEL_TOK_MULEQ:  u8 = 10;
const EEL_TOK_DIVEQ:  u8 = 11;
const EEL_TOK_MODEQ:  u8 = 12;
const EEL_TOK_POWEQ:  u8 = 13;
const EEL_TOK_PLUS:   u8 = 14;
const EEL_TOK_MINUS:  u8 = 15;
const EEL_TOK_MUL:    u8 = 16;
const EEL_TOK_DIV:    u8 = 17;
const EEL_TOK_MOD:    u8 = 18;
const EEL_TOK_POW:    u8 = 19;
const EEL_TOK_EQ:     u8 = 20;
const EEL_TOK_NE:     u8 = 21;
const EEL_TOK_LT:     u8 = 22;
const EEL_TOK_LE:     u8 = 23;
const EEL_TOK_GT:     u8 = 24;
const EEL_TOK_GE:     u8 = 25;
const EEL_TOK_AND:    u8 = 26;
const EEL_TOK_OR:     u8 = 27;
const EEL_TOK_NOT:    u8 = 28;
const EEL_TOK_ERR:    u8 = 29;

struct EelParser {
    src:     const u8[:] = "",
    pos:     i64         = 0,
    tok:     u8          = 0,
    num_val: f64         = 0.0,
    id_s:    i64         = 0,
    id_e:    i64         = 0,
    depth:   i64         = 0,
}

inline fn eel_is_alpha(b: u8) -> bool {
    return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || b == '_';
}

inline fn eel_is_digit(b: u8) -> bool {
    return b >= '0' && b <= '9';
}

fn eel_skip_ws(p: EelParser&) {
    let n = p.src.len;
    while p.pos < n {
        let b = p.src[p.pos];
        if b == ' ' || b == '\t' || b == '\r' || b == '\n' {
            p.pos += 1;
            continue;
        }
        if b == '/' && p.pos + 1 < n && p.src[p.pos + 1] == '/' {
            p.pos += 2;
            while p.pos < n && p.src[p.pos] != '\n' { p.pos += 1; }
            continue;
        }
        if b == '/' && p.pos + 1 < n && p.src[p.pos + 1] == '*' {
            p.pos += 2;
            while p.pos + 1 < n && !(p.src[p.pos] == '*' && p.src[p.pos + 1] == '/') {
                p.pos += 1;
            }
            p.pos = min(n, p.pos + 2);
            continue;
        }
        break;
    }
}

fn eel_lex_number(p: EelParser&) -> bool {
    let n = p.src.len;
    var v: f64 = 0.0;
    var has_digit = false;
    while p.pos < n && eel_is_digit(p.src[p.pos]) {
        v = v * 10.0 + (p.src[p.pos] - '0');
        p.pos += 1;
        has_digit = true;
    }
    if p.pos < n && p.src[p.pos] == '.' {
        p.pos += 1;
        var frac = 0.1;
        while p.pos < n && eel_is_digit(p.src[p.pos]) {
            v += (p.src[p.pos] - '0') * frac;
            frac *= 0.1;
            p.pos += 1;
            has_digit = true;
        }
    }
    guard has_digit else { return false; }
    if p.pos < n && (p.src[p.pos] == 'e' || p.src[p.pos] == 'E') {
        p.pos += 1;
        var esign: f64 = 1.0;
        if p.pos < n && (p.src[p.pos] == '+' || p.src[p.pos] == '-') {
            if p.src[p.pos] == '-' { esign = -1.0; }
            p.pos += 1;
        }
        guard p.pos < n && eel_is_digit(p.src[p.pos]) else { return false; }
        var exp_v: f64 = 0.0;
        while p.pos < n && eel_is_digit(p.src[p.pos]) {
            exp_v = exp_v * 10.0 + (p.src[p.pos] - '0');
            p.pos += 1;
        }
        v *= kometa_dsp::dsp_pow10(clamp(esign * exp_v, -300.0, 300.0));
    }
    p.num_val = eel_finite(v);
    p.tok = EEL_TOK_NUM;
    return true;
}

fn eel_next(p: EelParser&) {
    eel_skip_ws(p);
    let n = p.src.len;
    if p.pos >= n { p.tok = EEL_TOK_EOF; return; }
    let b = p.src[p.pos];
    if eel_is_digit(b) || (b == '.' && p.pos + 1 < n && eel_is_digit(p.src[p.pos + 1])) {
        if !eel_lex_number(p) { p.tok = EEL_TOK_ERR; }
        return;
    }
    if b == '$' && p.pos + 1 < n && eel_is_alpha(p.src[p.pos + 1]) {
        p.pos += 1;
        let s = p.pos;
        while p.pos < n && (eel_is_alpha(p.src[p.pos]) || eel_is_digit(p.src[p.pos])) { p.pos += 1; }
        let nm = p.src[s..p.pos];
        if eel_eq_ci(nm, "pi") {
            p.num_val = kometa_dsp::DSP_PI;
            p.tok = EEL_TOK_NUM;
        } else if eel_eq_ci(nm, "e") {
            p.num_val = 2.7182818284590452;
            p.tok = EEL_TOK_NUM;
        } else if eel_eq_ci(nm, "phi") {
            p.num_val = 1.6180339887498948;
            p.tok = EEL_TOK_NUM;
        } else {
            p.tok = EEL_TOK_ERR;
        }
        return;
    }
    if eel_is_alpha(b) {
        p.id_s = p.pos;
        while p.pos < n && (eel_is_alpha(p.src[p.pos]) || eel_is_digit(p.src[p.pos])) { p.pos += 1; }
        p.id_e = p.pos;
        p.tok = EEL_TOK_IDENT;
        return;
    }
    p.pos += 1;
    let nx: u8 = if p.pos < p.src.len { p.src[p.pos] } else { 0 };
    if b == ';' { p.tok = EEL_TOK_SEMI; return; }
    if b == ',' { p.tok = EEL_TOK_COMMA; return; }
    if b == '(' { p.tok = EEL_TOK_LPAREN; return; }
    if b == ')' { p.tok = EEL_TOK_RPAREN; return; }
    if b == '=' {
        if nx == '=' { p.pos += 1; p.tok = EEL_TOK_EQ; } else { p.tok = EEL_TOK_ASSIGN; }
        return;
    }
    if b == '!' {
        if nx == '=' { p.pos += 1; p.tok = EEL_TOK_NE; } else { p.tok = EEL_TOK_NOT; }
        return;
    }
    if b == '<' {
        if nx == '=' { p.pos += 1; p.tok = EEL_TOK_LE; } else { p.tok = EEL_TOK_LT; }
        return;
    }
    if b == '>' {
        if nx == '=' { p.pos += 1; p.tok = EEL_TOK_GE; } else { p.tok = EEL_TOK_GT; }
        return;
    }
    if b == '+' {
        if nx == '=' { p.pos += 1; p.tok = EEL_TOK_ADDEQ; } else { p.tok = EEL_TOK_PLUS; }
        return;
    }
    if b == '-' {
        if nx == '=' { p.pos += 1; p.tok = EEL_TOK_SUBEQ; } else { p.tok = EEL_TOK_MINUS; }
        return;
    }
    if b == '*' {
        if nx == '=' { p.pos += 1; p.tok = EEL_TOK_MULEQ; } else { p.tok = EEL_TOK_MUL; }
        return;
    }
    if b == '/' {
        if nx == '=' { p.pos += 1; p.tok = EEL_TOK_DIVEQ; } else { p.tok = EEL_TOK_DIV; }
        return;
    }
    if b == '%' {
        if nx == '=' { p.pos += 1; p.tok = EEL_TOK_MODEQ; } else { p.tok = EEL_TOK_MOD; }
        return;
    }
    if b == '^' {
        if nx == '=' { p.pos += 1; p.tok = EEL_TOK_POWEQ; } else { p.tok = EEL_TOK_POW; }
        return;
    }
    if b == '&' {
        if nx == '&' { p.pos += 1; }
        p.tok = EEL_TOK_AND;
        return;
    }
    if b == '|' {
        if nx == '|' { p.pos += 1; }
        p.tok = EEL_TOK_OR;
        return;
    }
    p.tok = EEL_TOK_ERR;
}

fn eel_emit(prog: EelProgram&, op: u8, aux: u8, idx: i16) -> bool {
    guard prog.op_count < EEL_MAX_OPS else { return false; }
    prog.ops[prog.op_count] = EelOp { op: op, aux: aux, idx: idx };
    prog.op_count += 1;
    return true;
}

fn eel_emit_const(prog: EelProgram&, v: f64) -> bool {
    let val = eel_finite(v);
    for i in prog.const_count {
        if prog.consts[i] == val {
            return eel_emit(prog, EEL_OP_CONST, 0, i as! i16);
        }
    }
    guard prog.const_count < EEL_MAX_CONSTS else { return false; }
    let ci = prog.const_count;
    prog.consts[ci] = val;
    prog.const_count += 1;
    return eel_emit(prog, EEL_OP_CONST, 0, ci as! i16);
}

fn eel_builtin_info(name: const u8[:]) -> u8, i64 {
    if eel_eq_ci(name, "sin") { return EEL_FN_SIN, 1; }
    if eel_eq_ci(name, "cos") { return EEL_FN_COS, 1; }
    if eel_eq_ci(name, "tan") { return EEL_FN_TAN, 1; }
    if eel_eq_ci(name, "asin") { return EEL_FN_ASIN, 1; }
    if eel_eq_ci(name, "acos") { return EEL_FN_ACOS, 1; }
    if eel_eq_ci(name, "atan") { return EEL_FN_ATAN, 1; }
    if eel_eq_ci(name, "sqrt") { return EEL_FN_SQRT, 1; }
    if eel_eq_ci(name, "exp") { return EEL_FN_EXP, 1; }
    if eel_eq_ci(name, "log") { return EEL_FN_LOG, 1; }
    if eel_eq_ci(name, "log10") { return EEL_FN_LOG10, 1; }
    if eel_eq_ci(name, "abs") { return EEL_FN_ABS, 1; }
    if eel_eq_ci(name, "bnot") { return EEL_FN_BNOT, 1; }
    if eel_eq_ci(name, "rand") { return EEL_FN_RAND, 1; }
    if eel_eq_ci(name, "int") { return EEL_FN_INT, 1; }
    if eel_eq_ci(name, "floor") { return EEL_FN_FLOOR, 1; }
    if eel_eq_ci(name, "ceil") { return EEL_FN_CEIL, 1; }
    if eel_eq_ci(name, "sqr") { return EEL_FN_SQR, 1; }
    if eel_eq_ci(name, "sign") { return EEL_FN_SIGN, 1; }
    if eel_eq_ci(name, "atan2") { return EEL_FN_ATAN2, 2; }
    if eel_eq_ci(name, "pow") { return EEL_FN_POW, 2; }
    if eel_eq_ci(name, "min") { return EEL_FN_MIN, 2; }
    if eel_eq_ci(name, "max") { return EEL_FN_MAX, 2; }
    if eel_eq_ci(name, "equal") { return EEL_FN_EQUAL, 2; }
    if eel_eq_ci(name, "above") { return EEL_FN_ABOVE, 2; }
    if eel_eq_ci(name, "below") { return EEL_FN_BELOW, 2; }
    if eel_eq_ci(name, "band") { return EEL_FN_BAND, 2; }
    if eel_eq_ci(name, "bor") { return EEL_FN_BOR, 2; }
    if eel_eq_ci(name, "sigmoid") { return EEL_FN_SIGMOID, 2; }
    if eel_eq_ci(name, "clamp") { return EEL_FN_CLAMP, 3; }
    return 0, 0;
}

fn eel_binop_info(tok: u8) -> u8, i64, bool {
    if tok == EEL_TOK_OR { return EEL_OP_BOR, 1, false; }
    if tok == EEL_TOK_AND { return EEL_OP_BAND, 2, false; }
    if tok == EEL_TOK_EQ { return EEL_OP_EQ, 3, false; }
    if tok == EEL_TOK_NE { return EEL_OP_NE, 3, false; }
    if tok == EEL_TOK_LT { return EEL_OP_LT, 4, false; }
    if tok == EEL_TOK_LE { return EEL_OP_LE, 4, false; }
    if tok == EEL_TOK_GT { return EEL_OP_GT, 4, false; }
    if tok == EEL_TOK_GE { return EEL_OP_GE, 4, false; }
    if tok == EEL_TOK_PLUS { return EEL_OP_ADD, 5, false; }
    if tok == EEL_TOK_MINUS { return EEL_OP_SUB, 5, false; }
    if tok == EEL_TOK_MUL { return EEL_OP_MUL, 6, false; }
    if tok == EEL_TOK_DIV { return EEL_OP_DIV, 6, false; }
    if tok == EEL_TOK_MOD { return EEL_OP_MOD, 6, false; }
    if tok == EEL_TOK_POW { return EEL_OP_POW, 7, true; }
    return 0, -1, false;
}

inline fn eel_assign_binop(tok: u8) -> u8 {
    if tok == EEL_TOK_ADDEQ { return EEL_OP_ADD; }
    if tok == EEL_TOK_SUBEQ { return EEL_OP_SUB; }
    if tok == EEL_TOK_MULEQ { return EEL_OP_MUL; }
    if tok == EEL_TOK_DIVEQ { return EEL_OP_DIV; }
    if tok == EEL_TOK_MODEQ { return EEL_OP_MOD; }
    if tok == EEL_TOK_POWEQ { return EEL_OP_POW; }
    return 0;
}

recursive fn eel_parse_call(p: EelParser&, prog: EelProgram&, sym: EelSymTab&, name: const u8[:]) -> bool {
    guard p.tok == EEL_TOK_LPAREN else { return false; }
    eel_next(p);
    if eel_eq_ci(name, "if") {
        guard eel_parse_expr(p, prog, sym, 0) else { return false; }
        guard p.tok == EEL_TOK_COMMA else { return false; }
        eel_next(p);
        let jz_idx = prog.op_count;
        guard eel_emit(prog, EEL_OP_JZ, 0, 0) else { return false; }
        guard eel_parse_expr(p, prog, sym, 0) else { return false; }
        guard p.tok == EEL_TOK_COMMA else { return false; }
        eel_next(p);
        let jmp_idx = prog.op_count;
        guard eel_emit(prog, EEL_OP_JMP, 0, 0) else { return false; }
        prog.ops[jz_idx].idx = prog.op_count as! i16;
        guard eel_parse_expr(p, prog, sym, 0) else { return false; }
        guard p.tok == EEL_TOK_RPAREN else { return false; }
        eel_next(p);
        prog.ops[jmp_idx].idx = prog.op_count as! i16;
        return true;
    }
    if eel_eq_ci(name, "exec2") || eel_eq_ci(name, "exec3") {
        let argc: i64 = if eel_eq_ci(name, "exec2") { 2 } else { 3 };
        for ai in argc {
            if ai > 0 {
                guard eel_emit(prog, EEL_OP_POP, 0, 0) else { return false; }
                guard p.tok == EEL_TOK_COMMA else { return false; }
                eel_next(p);
            }
            guard eel_parse_expr(p, prog, sym, 0) else { return false; }
        }
        guard p.tok == EEL_TOK_RPAREN else { return false; }
        eel_next(p);
        return true;
    }
    let fn_id, argc = eel_builtin_info(name);
    guard fn_id != 0 && argc >= 1 && argc <= 3 else { return false; }
    for ai in argc {
        if ai > 0 {
            guard p.tok == EEL_TOK_COMMA else { return false; }
            eel_next(p);
        }
        guard eel_parse_expr(p, prog, sym, 0) else { return false; }
    }
    guard p.tok == EEL_TOK_RPAREN else { return false; }
    eel_next(p);
    let op: u8 = if argc == 1 { EEL_OP_CALL1 } else if argc == 2 { EEL_OP_CALL2 } else { EEL_OP_CALL3 };
    return eel_emit(prog, op, fn_id, 0);
}

recursive fn eel_parse_unary(p: EelParser&, prog: EelProgram&, sym: EelSymTab&) -> bool {
    var uops:   u8[48] = [0; 48];
    var n_uops: i64    = 0;
    while p.tok == EEL_TOK_MINUS || p.tok == EEL_TOK_PLUS || p.tok == EEL_TOK_NOT {
        guard n_uops < 48 else { return false; }
        uops[n_uops] = p.tok;
        n_uops += 1;
        eel_next(p);
    }
    if p.tok == EEL_TOK_NUM {
        let v = p.num_val;
        eel_next(p);
        guard eel_emit_const(prog, v) else { return false; }
    } else if p.tok == EEL_TOK_LPAREN {
        eel_next(p);
        guard eel_parse_expr(p, prog, sym, 0) else { return false; }
        guard p.tok == EEL_TOK_RPAREN else { return false; }
        eel_next(p);
    } else if p.tok == EEL_TOK_IDENT {
        let id_s = p.id_s;
        let id_e = p.id_e;
        eel_next(p);
        if p.tok == EEL_TOK_LPAREN {
            guard eel_parse_call(p, prog, sym, p.src[id_s..id_e]) else { return false; }
        } else {
            let vidx = eel_sym_intern(sym, p.src[id_s..id_e]);
            guard vidx >= 0 else { return false; }
            guard eel_emit(prog, EEL_OP_LOAD, 0, vidx as! i16) else { return false; }
        }
    } else {
        return false;
    }
    var i = n_uops - 1;
    while i >= 0 {
        if uops[i] == EEL_TOK_MINUS {
            guard eel_emit(prog, EEL_OP_NEG, 0, 0) else { return false; }
        } else if uops[i] == EEL_TOK_NOT {
            guard eel_emit(prog, EEL_OP_BNOT, 0, 0) else { return false; }
        }
        i -= 1;
    }
    return true;
}

recursive fn eel_parse_expr(p: EelParser&, prog: EelProgram&, sym: EelSymTab&, min_prec: i64) -> bool {
    guard p.depth < 48 else { return false; }
    p.depth += 1;
    defer p.depth -= 1;

    if min_prec == 0 && p.tok == EEL_TOK_IDENT {
        let id_s = p.id_s;
        let id_e = p.id_e;
        eel_next(p);
        if p.tok >= EEL_TOK_ASSIGN && p.tok <= EEL_TOK_POWEQ {
            let vidx = eel_sym_intern(sym, p.src[id_s..id_e]);
            guard vidx >= 0 else { return false; }
            let aop = p.tok;
            eel_next(p);
            let binop = eel_assign_binop(aop);
            if binop != 0 {
                guard eel_emit(prog, EEL_OP_LOAD, 0, vidx as! i16) else { return false; }
            }
            guard eel_parse_expr(p, prog, sym, 0) else { return false; }
            if binop != 0 {
                guard eel_emit(prog, binop, 0, 0) else { return false; }
            }
            return eel_emit(prog, EEL_OP_STORE, 0, vidx as! i16);
        } else if p.tok == EEL_TOK_LPAREN {
            guard eel_parse_call(p, prog, sym, p.src[id_s..id_e]) else { return false; }
        } else {
            let vidx = eel_sym_intern(sym, p.src[id_s..id_e]);
            guard vidx >= 0 else { return false; }
            guard eel_emit(prog, EEL_OP_LOAD, 0, vidx as! i16) else { return false; }
        }
    } else {
        guard eel_parse_unary(p, prog, sym) else { return false; }
    }

    loop {
        let op, prec, right_assoc = eel_binop_info(p.tok);
        if prec < min_prec { break; }
        eel_next(p);
        let next_min = if right_assoc { prec } else { prec + 1 };
        guard eel_parse_expr(p, prog, sym, next_min) else { return false; }
        guard eel_emit(prog, op, 0, 0) else { return false; }
    }
    return true;
}

// Compiles EEL2 statements against a shared symbol table `sym`.
//
// Example:
//   var sym = EelSymTab { .. }; eel_sym_init(sym);
//   let ok = eel_compile_sym("zoom = zoom + 0.1 * sin(time);", prog, sym);
fn eel_compile_sym(src: const u8[:], prog: EelProgram&, sym: EelSymTab&) -> bool {
    if sym.count < EEL_FIXED_VAR_COUNT { eel_sym_init(sym); }
    let saved_sym_cnt = sym.count;
    prog.op_count = 0;
    prog.const_count = 0;
    prog.compiled = false;
    var ok = false;
    defer if !ok {
        prog.op_count = 0;
        prog.const_count = 0;
        prog.compiled = false;
        sym.count = saved_sym_cnt;
    }

    var p = EelParser { src: src, .. };
    eel_next(p);
    while p.tok != EEL_TOK_EOF {
        if p.tok == EEL_TOK_SEMI {
            eel_next(p);
            continue;
        }
        guard p.tok != EEL_TOK_ERR else { return false; }
        guard eel_parse_expr(p, prog, sym, 0) else { return false; }
        guard eel_emit(prog, EEL_OP_POP, 0, 0) else { return false; }
        if p.tok == EEL_TOK_SEMI {
            eel_next(p);
        } else if p.tok != EEL_TOK_EOF {
            return false;
        }
    }
    prog.compiled = true;
    ok = true;
    return true;
}

fn eel_compile(src: const u8[:], prog: EelProgram&) -> bool {
    var sym = EelSymTab { .. };
    eel_sym_init(sym);
    return eel_compile_sym(src, prog, sym);
}

fn eel_pow_val(x: f64, y: f64) -> f64 {
    guard kometa_dsp::dsp_is_finite(x) && kometa_dsp::dsp_is_finite(y) else { return 0.0; }
    if y == 0.0 || x == 1.0 { return 1.0; }
    if x == 0.0 { return 0.0; }
    if x < 0.0 {
        if y >= 4.5e15 || y <= -4.5e15 { return 0.0; }
        let yi = y as! i64;
        guard yi == y else { return 0.0; }
        let mag = kometa_dsp::dsp_exp2(y * kometa_dsp::dsp_log2(-x));
        return eel_finite(if (yi & 1) != 0 { -mag } else { mag });
    }
    return eel_finite(kometa_dsp::dsp_exp2(y * kometa_dsp::dsp_log2(x)));
}

fn eel_floor_val(x: f64) -> f64 {
    let v = eel_finite(x);
    if v >= 4.5e15 || v <= -4.5e15 { return v; }
    let i = v as! i64;
    let fi = i as f64;
    return if fi > v { fi - 1.0 } else { fi };
}

fn eel_ceil_val(x: f64) -> f64 {
    let v = eel_finite(x);
    if v >= 4.5e15 || v <= -4.5e15 { return v; }
    let i = v as! i64;
    let fi = i as f64;
    return if fi < v { fi + 1.0 } else { fi };
}

fn eel_int_val(x: f64) -> f64 {
    let v = eel_finite(x);
    if v >= 4.5e15 || v <= -4.5e15 { return v; }
    return v as! i64;
}

inline fn eel_wrap_tau(x_in: f64) -> f64 {
    let x = eel_finite(x_in);
    if x >= 1e15 || x <= -1e15 { return 0.0; }
    if x >= -kometa_dsp::DSP_PI && x <= kometa_dsp::DSP_PI { return x; }
    return x - eel_floor_val(x / kometa_dsp::DSP_TAU) * kometa_dsp::DSP_TAU;
}

inline fn eel_seed_u64(v_in: f64) -> u64 {
    let v = eel_finite(v_in);
    let av = if v < 0.0 { -v } else { v };
    let c = clamp(av, 0.0, 4.5e15);
    return (c as! i64) as! u64;
}

struct EelRng {
    state: u64 = 0,
}

fn eel_call1(fn_id: u8, x_in: f64, rng: EelRng&) -> f64 {
    let x = eel_finite(x_in);
    if fn_id == EEL_FN_SIN { return eel_finite(kometa_dsp::dsp_sin(eel_wrap_tau(x))); }
    if fn_id == EEL_FN_COS { return eel_finite(kometa_dsp::dsp_cos(eel_wrap_tau(x))); }
    if fn_id == EEL_FN_TAN {
        let xr = eel_wrap_tau(x);
        let c = kometa_dsp::dsp_cos(xr);
        if (if c < 0.0 { -c } else { c }) < 1e-12 { return 0.0; }
        return eel_finite(kometa_dsp::dsp_sin(xr) / c);
    }
    if fn_id == EEL_FN_ASIN {
        let xc = clamp(x, -1.0, 1.0);
        return eel_finite(kometa_dsp::biquad_atan2(xc, kometa_dsp::dsp_sqrt(max(0.0, 1.0 - xc * xc))));
    }
    if fn_id == EEL_FN_ACOS {
        let xc = clamp(x, -1.0, 1.0);
        return eel_finite(kometa_dsp::biquad_atan2(kometa_dsp::dsp_sqrt(max(0.0, 1.0 - xc * xc)), xc));
    }
    if fn_id == EEL_FN_ATAN { return eel_finite(kometa_dsp::biquad_atan2(x, 1.0)); }
    if fn_id == EEL_FN_SQRT { return eel_finite(kometa_dsp::dsp_sqrt(x)); }
    if fn_id == EEL_FN_EXP { return eel_finite(kometa_dsp::dsp_exp2(x * kometa_dsp::DSP_INV_LN2)); }
    if fn_id == EEL_FN_LOG {
        if x <= 0.0 { return 0.0; }
        return eel_finite(kometa_dsp::dsp_log2(x) * kometa_dsp::DSP_LN2);
    }
    if fn_id == EEL_FN_LOG10 {
        if x <= 0.0 { return 0.0; }
        return eel_finite(kometa_dsp::dsp_log10(x));
    }
    if fn_id == EEL_FN_ABS { return if x < 0.0 { -x } else { x }; }
    if fn_id == EEL_FN_BNOT {
        let ax = if x < 0.0 { -x } else { x };
        return if ax <= 1e-9 { 1.0 } else { 0.0 };
    }
    if fn_id == EEL_FN_RAND {
        guard x > 0.0 else { return 0.0; }
        rng.state = rng.state * 6364136223846793005 + 1442695040888963407;
        let unit = (((rng.state >> 16) & 0xFFFFFFFF) as f64) * (1.0 / 4294967296.0);
        if x >= 1.0 { return eel_floor_val(unit * eel_floor_val(x)); }
        return unit * x;
    }
    if fn_id == EEL_FN_INT { return eel_int_val(x); }
    if fn_id == EEL_FN_FLOOR { return eel_floor_val(x); }
    if fn_id == EEL_FN_CEIL { return eel_ceil_val(x); }
    if fn_id == EEL_FN_SQR { return eel_finite(x * x); }
    if fn_id == EEL_FN_SIGN {
        if x > 0.0 { return 1.0; }
        if x < 0.0 { return -1.0; }
        return 0.0;
    }
    return 0.0;
}

fn eel_call2(fn_id: u8, a_in: f64, b_in: f64) -> f64 {
    let a = eel_finite(a_in);
    let b = eel_finite(b_in);
    if fn_id == EEL_FN_ATAN2 { return eel_finite(kometa_dsp::biquad_atan2(a, b)); }
    if fn_id == EEL_FN_POW { return eel_pow_val(a, b); }
    if fn_id == EEL_FN_MIN { return min(a, b); }
    if fn_id == EEL_FN_MAX { return max(a, b); }
    if fn_id == EEL_FN_EQUAL {
        let d = a - b;
        return if (if d < 0.0 { -d } else { d }) < 1e-6 { 1.0 } else { 0.0 };
    }
    if fn_id == EEL_FN_ABOVE { return if a > b { 1.0 } else { 0.0 }; }
    if fn_id == EEL_FN_BELOW { return if a < b { 1.0 } else { 0.0 }; }
    if fn_id == EEL_FN_BAND {
        let aa = if a < 0.0 { -a } else { a };
        let ab = if b < 0.0 { -b } else { b };
        return if aa > 1e-9 && ab > 1e-9 { 1.0 } else { 0.0 };
    }
    if fn_id == EEL_FN_BOR {
        let aa = if a < 0.0 { -a } else { a };
        let ab = if b < 0.0 { -b } else { b };
        return if aa > 1e-9 || ab > 1e-9 { 1.0 } else { 0.0 };
    }
    if fn_id == EEL_FN_SIGMOID {
        let ex = eel_finite(kometa_dsp::dsp_exp2(-b * a * kometa_dsp::DSP_INV_LN2));
        return eel_finite(1.0 / (1.0 + ex));
    }
    return 0.0;
}

// Evaluates compiled EEL2 bytecode `prog` in-place on `vars` with zero heap/data-stack allocations.
//
// Example:
//   eel_eval(prog, vars[..]);
fn eel_eval(prog: const EelProgram&, vars: f64[:]) {
    guard prog.compiled && prog.op_count > 0 else { return; }
    var st: f64[64] = [0.0; 64];
    var sp: i64     = 0;
    var ip: i64     = 0;
    let ft = if vars.len > EEL_VAR_TIME { vars[EEL_VAR_TIME] } else { 0.0 };
    let ff = if vars.len > EEL_VAR_FRAME { vars[EEL_VAR_FRAME] } else { 0.0 };
    var rng = EelRng {
        state: (eel_seed_u64(ff) * 1000003) ^ (eel_seed_u64(ft * 1000.0) * 2654435761) ^ 0x123456789ABCDEF,
    };

    let cnt = min(prog.op_count, EEL_MAX_OPS);
    var steps: i64 = 0;
    while ip >= 0 && ip < cnt && steps < 4096 {
        steps += 1;
        let ins = prog.ops[ip];
        let op = ins.op;
        ip += 1;
        if op == EEL_OP_CONST {
            guard sp < EEL_VM_STACK_MAX && ins.idx >= 0 && ins.idx < prog.const_count else { return; }
            st[sp] = prog.consts[ins.idx];
            sp += 1;
        } else if op == EEL_OP_LOAD {
            guard sp < EEL_VM_STACK_MAX else { return; }
            let vi = ins.idx as i64;
            st[sp] = if vi >= 0 && vi < vars.len { eel_finite(vars[vi]) } else { 0.0 };
            sp += 1;
        } else if op == EEL_OP_STORE {
            guard sp >= 1 else { return; }
            let vi = ins.idx as i64;
            let v = eel_finite(st[sp - 1]);
            if vi >= 0 && vi < vars.len { vars[vi] = v; }
            st[sp - 1] = v;
        } else if op == EEL_OP_POP {
            if sp > 0 { sp -= 1; }
        } else if op == EEL_OP_NEG {
            guard sp >= 1 else { return; }
            st[sp - 1] = eel_finite(-st[sp - 1]);
        } else if op == EEL_OP_BNOT {
            guard sp >= 1 else { return; }
            let ax = if st[sp - 1] < 0.0 { -st[sp - 1] } else { st[sp - 1] };
            st[sp - 1] = if ax <= 1e-9 { 1.0 } else { 0.0 };
        } else if op == EEL_OP_JZ {
            guard sp >= 1 else { return; }
            sp -= 1;
            let ax = if st[sp] < 0.0 { -st[sp] } else { st[sp] };
            if ax <= 1e-9 { ip = ins.idx; }
        } else if op == EEL_OP_JMP {
            ip = ins.idx;
        } else if op == EEL_OP_CALL1 {
            guard sp >= 1 else { return; }
            st[sp - 1] = eel_call1(ins.aux, st[sp - 1], rng);
        } else if op == EEL_OP_CALL2 {
            guard sp >= 2 else { return; }
            sp -= 1;
            st[sp - 1] = eel_call2(ins.aux, st[sp - 1], st[sp]);
        } else if op == EEL_OP_CALL3 {
            guard sp >= 3 else { return; }
            sp -= 2;
            if ins.aux == EEL_FN_CLAMP {
                let lo = min(st[sp], st[sp + 1]);
                let hi = max(st[sp], st[sp + 1]);
                st[sp - 1] = clamp(eel_finite(st[sp - 1]), lo, hi);
            }
        } else if op >= EEL_OP_ADD && op <= EEL_OP_BOR {
            guard sp >= 2 else { return; }
            sp -= 1;
            let a = st[sp - 1];
            let b = st[sp];
            var r: f64 = 0.0;
            if op == EEL_OP_ADD { r = a + b; }
            else if op == EEL_OP_SUB { r = a - b; }
            else if op == EEL_OP_MUL { r = a * b; }
            else if op == EEL_OP_DIV {
                let ab = if b < 0.0 { -b } else { b };
                r = if ab < 1e-12 { 0.0 } else { a / b };
            } else if op == EEL_OP_MOD {
                let av = eel_int_val(a);
                let bv = eel_int_val(b);
                if bv == 0.0 || av >= 4.5e15 || av <= -4.5e15 || bv >= 4.5e15 || bv <= -4.5e15 {
                    r = 0.0;
                } else {
                    let ai = av as! i64;
                    let bi = bv as! i64;
                    r = if bi == 0 { 0.0 } else { ai % bi };
                }
            } else if op == EEL_OP_POW { r = eel_pow_val(a, b); }
            else if op == EEL_OP_EQ {
                let d = a - b;
                r = if (if d < 0.0 { -d } else { d }) < 1e-6 { 1.0 } else { 0.0 };
            } else if op == EEL_OP_NE {
                let d = a - b;
                r = if (if d < 0.0 { -d } else { d }) >= 1e-6 { 1.0 } else { 0.0 };
            } else if op == EEL_OP_LT { r = if a < b { 1.0 } else { 0.0 }; }
            else if op == EEL_OP_LE { r = if a <= b { 1.0 } else { 0.0 }; }
            else if op == EEL_OP_GT { r = if a > b { 1.0 } else { 0.0 }; }
            else if op == EEL_OP_GE { r = if a >= b { 1.0 } else { 0.0 }; }
            else if op == EEL_OP_BAND { r = eel_call2(EEL_FN_BAND, a, b); }
            else if op == EEL_OP_BOR { r = eel_call2(EEL_FN_BOR, a, b); }
            st[sp - 1] = eel_finite(r);
        } else {
            return;
        }
    }
}
