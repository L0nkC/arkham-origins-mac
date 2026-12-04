// D3D10/11 shader bytecode (DXBC, SM4/SM5) -> Metal Shading Language.
//
// Conventions of the generated code (shared with the D3D11 Metal backend):
//   * every DXBC register (r#, v#, o#, x#[]) is a float4 holding raw 32-bit values; integer ops bitcast
//     with as_type<>, so values round-trip exactly like typeless D3D registers.
//   * constant buffer cb# -> `constant float4 *cb# [[buffer(#)]]` (slots 0..13); vertex buffers live at
//     buffer(16 + slot) (set up by the host's vertex descriptor).
//   * t# -> texture(#), s# -> sampler(#). 1D textures are created by the host as 2D (height 1).
//   * VS inputs: v# -> [[attribute(#)]] (stage_in). Interpolants are linked BY REGISTER like D3D
//     hardware: VS o# <-> PS v# via [[user(r#)]], always float4.
//   * PS outputs: o# -> [[color(#)]].
// Must be compiled with fast math OFF.
#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "dxbc2msl.h"

// identifies this translator build: the persistent shader cache is discarded when it changes
const char dx_translator_stamp[] = __DATE__ " " __TIME__;

// ---- opcodes (D3D10_SB / D3D11_SB order) ----------------------------------------------------------
enum {
    OP_ADD, OP_AND, OP_BREAK, OP_BREAKC, OP_CALL, OP_CALLC, OP_CASE, OP_CONTINUE, OP_CONTINUEC, OP_CUT,
    OP_DEFAULT, OP_DERIV_RTX, OP_DERIV_RTY, OP_DISCARD, OP_DIV, OP_DP2, OP_DP3, OP_DP4, OP_ELSE, OP_EMIT,
    OP_EMITTHENCUT, OP_ENDIF, OP_ENDLOOP, OP_ENDSWITCH, OP_EQ, OP_EXP, OP_FRC, OP_FTOI, OP_FTOU, OP_GE,
    OP_IADD, OP_IF, OP_IEQ, OP_IGE, OP_ILT, OP_IMAD, OP_IMAX, OP_IMIN, OP_IMUL, OP_INE, OP_INEG, OP_ISHL,
    OP_ISHR, OP_ITOF, OP_LABEL, OP_LD, OP_LD_MS, OP_LOG, OP_LOOP, OP_LT, OP_MAD, OP_MIN, OP_MAX,
    OP_CUSTOMDATA, OP_MOV, OP_MOVC, OP_MUL, OP_NE, OP_NOP, OP_NOT, OP_OR, OP_RESINFO, OP_RET, OP_RETC,
    OP_ROUND_NE, OP_ROUND_NI, OP_ROUND_PI, OP_ROUND_Z, OP_RSQ, OP_SAMPLE, OP_SAMPLE_C, OP_SAMPLE_C_LZ,
    OP_SAMPLE_L, OP_SAMPLE_D, OP_SAMPLE_B, OP_SQRT, OP_SWITCH, OP_SINCOS, OP_UDIV, OP_ULT, OP_UGE, OP_UMUL,
    OP_UMAD, OP_UMAX, OP_UMIN, OP_USHR, OP_UTOF, OP_XOR, OP_DCL_RESOURCE, OP_DCL_CONSTANTBUFFER,
    OP_DCL_SAMPLER, OP_DCL_INDEXRANGE, OP_DCL_GS_OUTPUT_PRIMITIVE_TOPOLOGY, OP_DCL_GS_INPUT_PRIMITIVE,
    OP_DCL_MAXOUT, OP_DCL_INPUT, OP_DCL_INPUT_SGV, OP_DCL_INPUT_SIV, OP_DCL_INPUT_PS, OP_DCL_INPUT_PS_SGV,
    OP_DCL_INPUT_PS_SIV, OP_DCL_OUTPUT, OP_DCL_OUTPUT_SGV, OP_DCL_OUTPUT_SIV, OP_DCL_TEMPS,
    OP_DCL_INDEXABLE_TEMP, OP_DCL_GLOBAL_FLAGS, OP_RESERVED0, OP_LOD, OP_GATHER4, OP_SAMPLE_POS,
    OP_SAMPLE_INFO, OP_RESERVED1, OP_HS_DECLS, OP_HS_CONTROL_POINT_PHASE, OP_HS_FORK_PHASE, OP_HS_JOIN_PHASE,
    OP_EMIT_STREAM, OP_CUT_STREAM, OP_EMITTHENCUT_STREAM, OP_INTERFACE_CALL, OP_BUFINFO, OP_DERIV_RTX_COARSE,
    OP_DERIV_RTX_FINE, OP_DERIV_RTY_COARSE, OP_DERIV_RTY_FINE, OP_GATHER4_C, OP_GATHER4_PO, OP_GATHER4_PO_C,
    OP_RCP, OP_F32TOF16, OP_F16TOF32, OP_UADDC, OP_USUBB, OP_COUNTBITS, OP_FIRSTBIT_HI, OP_FIRSTBIT_LO,
    OP_FIRSTBIT_SHI, OP_UBFE, OP_IBFE, OP_BFI, OP_BFREV, OP_SWAPC, OP_DCL_STREAM, OP_DCL_FUNCTION_BODY,
    OP_DCL_FUNCTION_TABLE, OP_DCL_INTERFACE, OP_DCL_INPUT_CONTROL_POINT_COUNT,
    OP_DCL_OUTPUT_CONTROL_POINT_COUNT, OP_DCL_TESS_DOMAIN, OP_DCL_TESS_PARTITIONING,
    OP_DCL_TESS_OUTPUT_PRIMITIVE, OP_DCL_HS_MAX_TESSFACTOR, OP_DCL_HS_FORK_PHASE_INSTANCE_COUNT,
    OP_DCL_HS_JOIN_PHASE_INSTANCE_COUNT, OP_DCL_THREAD_GROUP,
    OP_EVAL_SNAPPED = 203, OP_EVAL_SAMPLE_INDEX = 204, OP_EVAL_CENTROID = 205, OP_DCL_GS_INSTANCE_COUNT = 206,
};

// operand types
enum {
    OT_TEMP = 0, OT_INPUT, OT_OUTPUT, OT_INDEXABLE_TEMP, OT_IMM32, OT_IMM64, OT_SAMPLER, OT_RESOURCE,
    OT_CB, OT_ICB, OT_LABEL, OT_INPUT_PRIMITIVEID, OT_OUTPUT_DEPTH, OT_NULL, OT_RASTERIZER,
    OT_OUTPUT_COVERAGE_MASK, OT_STREAM, OT_FUNCTION_BODY, OT_FUNCTION_TABLE, OT_INTERFACE, OT_FUNCTION_INPUT,
    OT_FUNCTION_OUTPUT, OT_OUTPUT_CONTROL_POINT_ID, OT_INPUT_FORK_INSTANCE_ID, OT_INPUT_JOIN_INSTANCE_ID,
    OT_INPUT_CONTROL_POINT, OT_OUTPUT_CONTROL_POINT, OT_INPUT_PATCH_CONSTANT, OT_INPUT_DOMAIN_POINT,
    OT_THIS_POINTER, OT_UAV, OT_TGSM, OT_THREAD_ID, OT_THREAD_GROUP_ID, OT_THREAD_ID_IN_GROUP,
    OT_INPUT_COVERAGE_MASK, OT_THREAD_ID_IN_GROUP_FLATTENED, OT_INPUT_GS_INSTANCE_ID, OT_OUTPUT_DEPTH_GE,
    OT_OUTPUT_DEPTH_LE, OT_CYCLE_COUNTER,
};

enum { TF = 0, TI = 1, TU = 2 };

typedef struct {
    uint8_t type, ncomp, mode, mask, swz[4], dim, mod;
    uint32_t idx[3];
    int rel[3];           // 1-based index into the relative-operand pool, 0 = none
    uint32_t imm[4];
} Opnd;

typedef struct {
    int op, sat, nz, nopnd;
    uint32_t tok;
    int8_t off[3];
    Opnd o[6];
} Ins;

typedef struct {
    char *buf; size_t len, cap;
} Str;

typedef struct {
    Str s;
    char *err; size_t errlen; int failed;
    DxInfo *info;
    Ins *ins; int nins, cins;
    Opnd *pool; int npool, cpool;
    int ntemps;
    uint32_t xsize[64];                 // indexable temp sizes (0 = undeclared)
    uint32_t *icb; int nicb;            // immediate constant buffer (dwords)
    uint8_t depth_tex[DX_MAX_SRV];
    uint8_t in_interp[32], in_sv[32], in_svmask[32];
    uint8_t out_sv[32], out_plain[32];
    uint32_t in_decl, out_decl;
    uint8_t clip_reg[8], clip_comp[8]; int nclip;
    int odepth, omask, use_vid, use_iid, use_prim, use_ff, use_sid, use_cov;
    int ind, base_ind;
    uint32_t extra_out;
    int mode, phase;                    // phase while decoding a hull shader: 0 decls, 1 control point, 2 fork, 3 join
    int8_t tf_reg[4], tf_comp[4];       // hs: o# register/component of tri edge factors 0..2 and the inside factor
} Ctx;

static void sput(Str *s, const char *fmt, ...) {
    va_list ap;
    for (;;) {
        va_start(ap, fmt);
        int n = vsnprintf(s->buf + s->len, s->cap - s->len, fmt, ap);
        va_end(ap);
        if (n < 0) return;
        if (s->len + (size_t)n < s->cap) { s->len += (size_t)n; return; }
        s->cap = s->cap * 2 + (size_t)n + 4096;
        s->buf = realloc(s->buf, s->cap);
    }
}
static void fail(Ctx *x, const char *fmt, ...) {
    if (x->failed) return;
    x->failed = 1;
    va_list ap; va_start(ap, fmt); vsnprintf(x->err, x->errlen, fmt, ap); va_end(ap);
}
static void line(Ctx *x, const char *fmt, ...) {
    for (int i = 0; i < x->ind + 1; i++) sput(&x->s, "  ");
    char tmp[8192];
    va_list ap; va_start(ap, fmt); vsnprintf(tmp, sizeof tmp, fmt, ap); va_end(ap);
    sput(&x->s, "%s\n", tmp);
}

// ---- container -----------------------------------------------------------------------------------
static const uint8_t *chunk(const uint8_t *b, size_t len, const char *tag, uint32_t *clen) {
    if (len < 32 || memcmp(b, "DXBC", 4)) return NULL;
    uint32_t n; memcpy(&n, b + 28, 4);
    for (uint32_t k = 0; k < n && 32 + 4 * k + 4 <= len; k++) {
        uint32_t off; memcpy(&off, b + 32 + 4 * k, 4);
        if ((size_t)off + 8 > len) continue;
        if (!memcmp(b + off, tag, 4)) {
            memcpy(clen, b + off + 4, 4);
            if ((size_t)off + 8 + *clen > len) return NULL;
            return b + off + 8;
        }
    }
    return NULL;
}

static int parse_sig(const uint8_t *c, uint32_t clen, int stride, DxSigElem *out, int max) {
    if (!c || clen < 8) return 0;
    uint32_t n; memcpy(&n, c, 4);
    int base = stride == 7 ? 1 : 0, k = 0;
    for (uint32_t i = 0; i < n && k < max; i++) {
        const uint8_t *e = c + 8 + 4 * stride * i;
        if (e + 4 * stride > c + clen) break;
        uint32_t w[7]; memcpy(w, e, 4 * stride);
        DxSigElem *d = &out[k++];
        memset(d, 0, sizeof *d);
        uint32_t no = w[base + 0];
        if (no < clen) { strncpy(d->name, (const char *)c + no, sizeof d->name - 1); }
        d->index = (uint8_t)w[base + 1];
        d->sv = (uint8_t)w[base + 2];
        d->comp = (uint8_t)w[base + 3];
        d->reg = (uint8_t)w[base + 4];
        d->mask = (uint8_t)(w[base + 5] & 0xF);
    }
    return k;
}

// ---- decoding ------------------------------------------------------------------------------------
static int dec_opnd(Ctx *x, const uint32_t *p, const uint32_t *end, Opnd *d);

static int pool_add(Ctx *x, const uint32_t *p, const uint32_t *end, int *used) {
    if (x->npool == x->cpool) { x->cpool = x->cpool * 2 + 64; x->pool = realloc(x->pool, sizeof(Opnd) * x->cpool); }
    int id = x->npool++;
    Opnd tmp;
    *used = dec_opnd(x, p, end, &tmp);
    x->pool[id] = tmp;
    return id + 1;
}

static int dec_opnd(Ctx *x, const uint32_t *p, const uint32_t *end, Opnd *d) {
    const uint32_t *s = p;
    if (p >= end) { fail(x, "operand past end"); return 1; }
    uint32_t t = *p++;
    memset(d, 0, sizeof *d);
    int nc = t & 3;
    d->ncomp = nc == 0 ? 0 : nc == 1 ? 1 : 4;
    for (int i = 0; i < 4; i++) d->swz[i] = (uint8_t)i;
    if (nc == 2) {
        d->mode = (t >> 2) & 3;
        if (d->mode == 0) d->mask = (t >> 4) & 15;
        else if (d->mode == 1) for (int i = 0; i < 4; i++) d->swz[i] = (t >> (4 + 2 * i)) & 3;
        else for (int i = 0; i < 4; i++) d->swz[i] = (t >> 4) & 3;
    } else if (nc == 1) {
        d->mode = 2;
        for (int i = 0; i < 4; i++) d->swz[i] = 0;
    }
    d->type = (t >> 12) & 0xFF;
    d->dim = (t >> 20) & 3;
    int rep[3] = { (t >> 22) & 7, (t >> 25) & 7, (t >> 28) & 7 };
    if (t >> 31) {
        uint32_t e;
        do {
            if (p >= end) { fail(x, "operand ext past end"); return (int)(p - s); }
            e = *p++;
            if ((e & 63) == 1) d->mod = (e >> 6) & 0xFF;
        } while (e >> 31);
    }
    if (d->type == OT_IMM32) {
        int k = d->ncomp;
        for (int i = 0; i < k && p < end; i++) d->imm[i] = *p++;
    } else if (d->type == OT_IMM64) {
        p += 2 * d->ncomp;
    }
    for (int i = 0; i < d->dim; i++) {
        switch (rep[i]) {
        case 0: d->idx[i] = *p++; break;
        case 1: d->idx[i] = *p; p += 2; break;
        case 2: { int u; d->rel[i] = pool_add(x, p, end, &u); p += u; break; }
        case 3: { d->idx[i] = *p++; int u; d->rel[i] = pool_add(x, p, end, &u); p += u; break; }
        case 4: { d->idx[i] = *p; p += 2; int u; d->rel[i] = pool_add(x, p, end, &u); p += u; break; }
        default: fail(x, "bad index representation %d", rep[i]);
        }
    }
    return (int)(p - s);
}

static int is_decl(int op) {
    return (op >= OP_DCL_RESOURCE && op <= OP_DCL_GLOBAL_FLAGS) ||
           (op >= OP_DCL_STREAM && op <= OP_DCL_THREAD_GROUP) || op == OP_DCL_GS_INSTANCE_COUNT ||
           op == OP_HS_DECLS || (op >= 156 && op <= 162);
}

static void decl(Ctx *x, int op, uint32_t tok, const uint32_t *p, const uint32_t *end) {
    DxInfo *info = x->info;
    Opnd d;
    switch (op) {
    case OP_DCL_RESOURCE: {
        dec_opnd(x, p, end, &d);
        uint32_t slot = d.idx[0];
        if (slot >= DX_MAX_SRV) { fail(x, "t%u out of range", slot); return; }
        info->tex_dim[slot] = (uint8_t)((tok >> 11) & 31);
        // return type token follows the operand: 4 bits per component (1 unorm 2 snorm 3 sint 4 uint 5 float)
        int u = dec_opnd(x, p, end, &d);
        uint32_t rt = (p + u < end) ? p[u] & 15 : 5;
        info->tex_ret[slot] = rt == 3 ? 1 : rt == 4 ? 2 : 0;
        break;
    }
    case OP_DCL_CONSTANTBUFFER:
        dec_opnd(x, p, end, &d);
        if (d.idx[0] < 14) { info->cbs |= 1u << d.idx[0]; info->cb_size[d.idx[0]] = (uint16_t)d.idx[1]; }
        break;
    case OP_DCL_SAMPLER:
        dec_opnd(x, p, end, &d);
        if (d.idx[0] < 32) info->samplers |= 1u << d.idx[0];
        break;
    case OP_DCL_INPUT: case OP_DCL_INPUT_SGV: case OP_DCL_INPUT_SIV:
    case OP_DCL_INPUT_PS: case OP_DCL_INPUT_PS_SGV: case OP_DCL_INPUT_PS_SIV: {
        int u = dec_opnd(x, p, end, &d);
        uint32_t sv = (op == OP_DCL_INPUT_SGV || op == OP_DCL_INPUT_SIV || op == OP_DCL_INPUT_PS_SGV ||
                       op == OP_DCL_INPUT_PS_SIV) && p + u < end ? p[u] : 0;
        if (d.type == OT_INPUT && d.dim == 1 && d.idx[0] < 32) {
            uint32_t r = d.idx[0];
            x->in_decl |= 1u << r;
            if (op >= OP_DCL_INPUT_PS && op <= OP_DCL_INPUT_PS_SIV) x->in_interp[r] = (uint8_t)((tok >> 11) & 15);
            if (sv) { x->in_sv[r] = (uint8_t)sv; x->in_svmask[r] = d.mask; }
            if (sv == DXSV_POSITION) info->pos_reg = (int)r;
            if (sv == DXSV_VERTEXID) x->use_vid = 1;
            if (sv == DXSV_INSTANCEID) x->use_iid = 1;
            if (sv == DXSV_FRONTFACE) x->use_ff = 1;
            if (sv == DXSV_SAMPLEINDEX) x->use_sid = 1;
            if (sv == DXSV_PRIMID) x->use_prim = 1;
        } else if (d.type == OT_INPUT_PRIMITIVEID) x->use_prim = 1;
        else if (d.type == OT_INPUT_COVERAGE_MASK) x->use_cov = 1;
        break;
    }
    case OP_DCL_OUTPUT: case OP_DCL_OUTPUT_SGV: case OP_DCL_OUTPUT_SIV: {
        int u = dec_opnd(x, p, end, &d);
        uint32_t sv = op != OP_DCL_OUTPUT && p + u < end ? p[u] : 0;
        if (d.type == OT_OUTPUT && d.idx[0] < 32 && info->stage == DX_HS) {
            uint32_t r = d.idx[0];
            if (x->phase == 1) info->cp_out_regs |= 1u << r;
            else {
                info->pc_out_regs |= 1u << r;
                int k = sv >= 17 && sv <= 19 ? (int)sv - 17 : sv == 20 ? 3 : -1;     // FINAL_TRI_{U,V,W}_EQ_0_EDGE, TRI_INSIDE
                if (k >= 0) { x->tf_reg[k] = (int8_t)r; x->tf_comp[k] = (int8_t)(d.mask & 1 ? 0 : d.mask & 2 ? 1 : d.mask & 4 ? 2 : 3); }
            }
        } else if (d.type == OT_OUTPUT && d.idx[0] < 32) {
            uint32_t r = d.idx[0];
            x->out_decl |= 1u << r;
            if (sv == DXSV_POSITION) { info->pos_reg = (int)r; x->out_sv[r] = DXSV_POSITION; }
            else if (sv == DXSV_CLIP) {
                x->out_sv[r] = DXSV_CLIP;
                for (int c = 0; c < 4; c++)
                    if ((d.mask >> c & 1) && x->nclip < 8) { x->clip_reg[x->nclip] = (uint8_t)r; x->clip_comp[x->nclip++] = (uint8_t)c; }
            } else if (sv == DXSV_CULL) x->out_sv[r] = DXSV_CULL;
            else x->out_plain[r] = 1;
        } else if (d.type == OT_OUTPUT_DEPTH || d.type == OT_OUTPUT_DEPTH_GE || d.type == OT_OUTPUT_DEPTH_LE)
            x->odepth = 1, info->writes_depth = 1;
        else if (d.type == OT_OUTPUT_COVERAGE_MASK) x->omask = 1;
        break;
    }
    case OP_DCL_TEMPS: if ((int)p[0] > x->ntemps) x->ntemps = (int)p[0]; break;   // hull shader phases declare their own
    case OP_DCL_INDEXABLE_TEMP:
        if (p[0] < 64 && p[1] > x->xsize[p[0]]) x->xsize[p[0]] = p[1];
        break;
    case OP_DCL_INPUT_CONTROL_POINT_COUNT: info->in_cp = (int)((tok >> 11) & 63); break;
    case OP_DCL_OUTPUT_CONTROL_POINT_COUNT: info->out_cp = (int)((tok >> 11) & 63); break;
    case OP_DCL_TESS_DOMAIN: info->tess_domain = (int)((tok >> 11) & 3); break;
    case OP_DCL_TESS_PARTITIONING: info->tess_partition = (int)((tok >> 11) & 7); break;
    case OP_DCL_TESS_OUTPUT_PRIMITIVE: info->tess_prim = (int)((tok >> 11) & 7); break;
    case OP_DCL_HS_MAX_TESSFACTOR: memcpy(&info->max_tess, p, 4); break;
    default: break;
    }
}

static int decode(Ctx *x, const uint32_t *code, size_t ndw) {
    if (ndw < 2) { fail(x, "short program"); return 0; }
    uint32_t ver = code[0];
    x->info->stage = (int)(ver >> 16);
    x->info->major = (int)((ver >> 4) & 15);
    x->info->minor = (int)(ver & 15);
    uint32_t total = code[1];
    if (total > ndw) total = (uint32_t)ndw;
    const uint32_t *p = code + 2, *end = code + total;
    while (p < end && !x->failed) {
        uint32_t tok = *p;
        int op = tok & 0x7FF;
        uint32_t len = (tok >> 24) & 0x7F;
        if (op == OP_CUSTOMDATA) {
            if (p + 1 >= end) break;
            len = p[1];
            if ((tok >> 11) == 3 && len >= 2) {   // immediate constant buffer
                x->nicb = (int)(len - 2);
                x->icb = malloc(4 * (x->nicb + 4));
                memcpy(x->icb, p + 2, 4 * x->nicb);
            }
            if (len == 0) break;
            p += len;
            continue;
        }
        if (len == 0) { fail(x, "zero-length instruction op %d", op); break; }
        const uint32_t *ie = p + len;
        if (ie > end) { fail(x, "instruction past end"); break; }
        const uint32_t *q = p + 1;
        Ins I; memset(&I, 0, sizeof I);
        I.op = op; I.tok = tok;
        I.sat = (tok >> 13) & 1;
        I.nz = (tok >> 18) & 1;
        if (tok >> 31) {
            uint32_t e;
            do {
                e = *q++;
                if ((e & 63) == 1) {
                    for (int k = 0; k < 3; k++) { int v = (e >> (9 + 4 * k)) & 15; I.off[k] = (int8_t)(v >= 8 ? v - 16 : v); }
                }
            } while ((e >> 31) && q < ie);
        }
        if (op == OP_HS_CONTROL_POINT_PHASE) x->phase = 1;
        else if (op == OP_HS_FORK_PHASE) x->phase = 2;
        else if (op == OP_HS_JOIN_PHASE) x->phase = 3;
        if (is_decl(op)) { decl(x, op, tok, q, ie); p = ie; continue; }
        while (q < ie && I.nopnd < 6) {
            int u = dec_opnd(x, q, ie, &I.o[I.nopnd++]);
            q += u;
        }
        if (x->nins == x->cins) { x->cins = x->cins * 2 + 256; x->ins = realloc(x->ins, sizeof(Ins) * x->cins); }
        x->ins[x->nins++] = I;
        p = ie;
    }
    return !x->failed;
}

// ---- expression helpers --------------------------------------------------------------------------
static const char *TN[3][5] = { { "", "float", "float2", "float3", "float4" },
                                 { "", "int", "int2", "int3", "int4" },
                                 { "", "uint", "uint2", "uint3", "uint4" } };
static const char XYZW[] = "xyzw";

static void src(Ctx *x, const Opnd *d, int ty, const uint8_t *comps, int n, char *out, size_t cap);

static void index_expr(Ctx *x, const Opnd *d, int i, char *out, size_t cap) {
    if (d->rel[i]) {
        char r[1024]; static const uint8_t c0[1] = { 0 };
        src(x, &x->pool[d->rel[i] - 1], TI, c0, 1, r, sizeof r);
        if (d->idx[i]) snprintf(out, cap, "(%s + %d)", r, (int)d->idx[i]);
        else snprintf(out, cap, "%s", r);
    } else snprintf(out, cap, "%u", d->idx[i]);
}

// register base name; returns 1 for a 4-vector, 0 for a scalar
static int base(Ctx *x, const Opnd *d, char *b, size_t cap) {
    char i0[1100], i1[1100];
    switch (d->type) {
    case OT_TEMP: snprintf(b, cap, "r%u", d->idx[0]); return 1;
    case OT_INPUT:
        if (d->dim == 2 && x->info->stage == DX_HS) { index_expr(x, d, 0, i0, sizeof i0); snprintf(b, cap, "vsout[cpi[%s] * ins + %uu]", i0, d->idx[1]); }
        else if (d->dim == 2 && x->info->stage == DX_DS) { index_expr(x, d, 0, i0, sizeof i0); snprintf(b, cap, "cpin[(%s) * cps + %uu]", i0, d->idx[1]); }
        else if (d->dim == 2) { index_expr(x, d, 0, i0, sizeof i0); snprintf(b, cap, "vcp[%s].v%u", i0, d->idx[1]); }
        else if (d->rel[0]) { index_expr(x, d, 0, i0, sizeof i0); snprintf(b, cap, "vin[%s]", i0); }
        else snprintf(b, cap, "v%u", d->idx[0]);
        return 1;
    case OT_OUTPUT:
        if (x->info->stage == DX_HS && x->phase >= 2) { index_expr(x, d, 0, i0, sizeof i0); snprintf(b, cap, "opc[%s]", i0); }
        else if (d->rel[0]) { index_expr(x, d, 0, i0, sizeof i0); snprintf(b, cap, "oreg[%s]", i0); }
        else snprintf(b, cap, "o%u", d->idx[0]);
        return 1;
    case OT_INDEXABLE_TEMP:
        index_expr(x, d, 1, i1, sizeof i1);
        snprintf(b, cap, "x%u[%s]", d->idx[0], i1);
        return 1;
    case OT_CB:
        index_expr(x, d, 1, i1, sizeof i1);
        snprintf(b, cap, "cb%u[%s]", d->idx[0], i1);
        return 1;
    case OT_ICB:
        index_expr(x, d, 0, i0, sizeof i0);
        snprintf(b, cap, "as_type<float4>(icb[%s])", i0);
        return 1;
    case OT_OUTPUT_DEPTH: case OT_OUTPUT_DEPTH_GE: case OT_OUTPUT_DEPTH_LE: snprintf(b, cap, "oDepth"); return 0;
    case OT_OUTPUT_COVERAGE_MASK: snprintf(b, cap, "oMask"); return 0;
    case OT_INPUT_PRIMITIVEID: snprintf(b, cap, "vPrim"); return 0;
    case OT_INPUT_COVERAGE_MASK: snprintf(b, cap, "vCoverage"); return 0;
    case OT_OUTPUT_CONTROL_POINT_ID: snprintf(b, cap, "vOutCP"); return 0;
    case OT_INPUT_FORK_INSTANCE_ID: case OT_INPUT_JOIN_INSTANCE_ID: snprintf(b, cap, "vInst"); return 0;
    case OT_INPUT_DOMAIN_POINT: snprintf(b, cap, "vDomain"); return 1;
    case OT_INPUT_CONTROL_POINT:
        index_expr(x, d, 0, i0, sizeof i0);
        if (x->info->stage == DX_HS) snprintf(b, cap, "vsout[cpi[%s] * ins + %uu]", i0, d->idx[1]);
        else snprintf(b, cap, "cpin[(%s) * cps + %uu]", i0, d->idx[1]);
        return 1;
    case OT_OUTPUT_CONTROL_POINT:
        index_expr(x, d, 0, i0, sizeof i0); snprintf(b, cap, "cpo[(%s) * ocs + %uu]", i0, d->idx[1]); return 1;
    case OT_INPUT_PATCH_CONSTANT:
        index_expr(x, d, 0, i0, sizeof i0);
        if (x->info->stage == DX_HS) { if (d->rel[0]) snprintf(b, cap, "opc[%s]", i0); else snprintf(b, cap, "opc[%u]", d->idx[0]); }
        else snprintf(b, cap, "pcin[%s]", i0);
        return 1;
    default:
        fail(x, "unsupported operand type %d", d->type);
        snprintf(b, cap, "0");
        return 0;
    }
}

static void lit(uint32_t v, int ty, char *out, size_t cap) {
    if (ty == TI) { snprintf(out, cap, "%d", (int32_t)v); return; }
    if (ty == TU) { snprintf(out, cap, "%uu", v); return; }
    float f; memcpy(&f, &v, 4);
    if (isfinite(f)) {
        char t[48]; snprintf(t, sizeof t, "%.9g", f);
        float back = strtof(t, NULL); uint32_t bb; memcpy(&bb, &back, 4);
        if (bb == v) {
            if (!strpbrk(t, ".en")) strcat(t, ".0");
            snprintf(out, cap, "%sf", t);
            return;
        }
    }
    snprintf(out, cap, "as_type<float>(0x%08xu)", v);
}

static void src(Ctx *x, const Opnd *d, int ty, const uint8_t *comps, int n, char *out, size_t cap) {
    char e[4096];
    if (d->type == OT_IMM32) {
        size_t l = 0;
        if (n > 1) l += (size_t)snprintf(e + l, sizeof e - l, "%s(", TN[ty][n]);
        for (int i = 0; i < n; i++) {
            int c = d->ncomp == 1 ? 0 : d->swz[comps[i]];
            char v[64]; lit(d->imm[c], ty, v, sizeof v);
            l += (size_t)snprintf(e + l, sizeof e - l, "%s%s", i ? ", " : "", v);
        }
        if (n > 1) snprintf(e + l, sizeof e - l, ")");
        if (ty == TF && d->mod) {}   // modifiers on immediates are folded below like any value
    } else {
        char b[3000];
        int vec = base(x, d, b, sizeof b);
        char sw[8]; int k = 0;
        if (vec) { for (int i = 0; i < n; i++) sw[k++] = XYZW[d->swz[comps[i]]]; }
        sw[k] = 0;
        char v[3200];
        if (vec) snprintf(v, sizeof v, "%s.%s", b, sw);
        else if (n > 1) snprintf(v, sizeof v, "float%d(%s)", n, b);
        else snprintf(v, sizeof v, "%s", b);
        if (ty == TF) snprintf(e, sizeof e, "%s", v);
        else snprintf(e, sizeof e, "as_type<%s>(%s)", TN[ty][n], v);
    }
    switch (d->mod) {
    case 1: snprintf(out, cap, "(-%s)", e); break;
    case 2: snprintf(out, cap, "abs(%s)", e); break;
    case 3: snprintf(out, cap, "(-abs(%s))", e); break;
    default: snprintf(out, cap, "%s", e); break;
    }
}

static const uint8_t C0123[4] = { 0, 1, 2, 3 };

// destination: returns component count written (0 = null operand)
static int dst(Ctx *x, const Opnd *d, char *lhs, size_t cap, uint8_t *comps) {
    if (d->type == OT_NULL) return 0;
    char b[3000];
    int vec = base(x, d, b, sizeof b);
    if (!vec) { snprintf(lhs, cap, "%s", b); comps[0] = 0; return 1; }
    int m = d->ncomp == 4 ? (d->mode == 0 ? d->mask : 15) : 1;
    if (d->ncomp == 1) m = 1;
    int n = 0; char sw[5];
    for (int c = 0; c < 4; c++) if (m >> c & 1) { comps[n] = (uint8_t)c; sw[n++] = XYZW[c]; }
    sw[n] = 0;
    if (!n) return 0;
    snprintf(lhs, cap, "%s.%s", b, sw);
    return n;
}

static void assign(Ctx *x, const char *lhs, int n, int rty, const char *e, int sat) {
    if (rty == TF) line(x, sat ? "%s = saturate(%s);" : "%s = %s;", lhs, e);
    else line(x, "%s = as_type<%s>(%s);", lhs, TN[TF][n], e);
}

static void expand(const char *fmt, char s[][4096], int n, char *out, size_t cap) {
    size_t l = 0;
    for (const char *f = fmt; *f && l + 1 < cap; f++) {
        if (*f != '$') { out[l++] = *f; continue; }
        f++;
        const char *ins = "";
        char tmp[16];
        switch (*f) {
        case '1': ins = s[0]; break;
        case '2': ins = s[1]; break;
        case '3': ins = s[2]; break;
        case 'F': ins = TN[TF][n]; break;
        case 'I': ins = TN[TI][n]; break;
        case 'U': ins = TN[TU][n]; break;
        case 'H': snprintf(tmp, sizeof tmp, n > 1 ? "half%d" : "half", n); ins = tmp; break;
        case 'S': snprintf(tmp, sizeof tmp, n > 1 ? "ushort%d" : "ushort", n); ins = tmp; break;
        case 'B': snprintf(tmp, sizeof tmp, n > 1 ? "bool%d" : "bool", n); ins = tmp; break;
        default: break;
        }
        size_t k = strlen(ins);
        if (l + k >= cap) k = cap - l - 1;
        memcpy(out + l, ins, k); l += k;
    }
    out[l] = 0;
}

static int tyc(char c) { return c == 'I' ? TI : c == 'U' ? TU : TF; }

// component-wise op: rty = result type, stys = source types ("FF", "UFF", ...)
static void alu(Ctx *x, const Ins *I, int rty, const char *stys, const char *fmt) {
    char lhs[3200]; uint8_t comps[4];
    int n = dst(x, &I->o[0], lhs, sizeof lhs, comps);
    if (!n) return;
    static _Thread_local char s[3][4096];   // per thread: pipelines translate on several background threads at once
    int ns = (int)strlen(stys);
    for (int i = 0; i < ns && i < 3; i++) src(x, &I->o[1 + i], tyc(stys[i]), comps, n, s[i], sizeof s[i]);
    static _Thread_local char e[16384];
    expand(fmt, s, n, e, sizeof e);
    assign(x, lhs, n, rty, e, I->sat);
}

static void dot(Ctx *x, const Ins *I, int k) {
    char lhs[3200]; uint8_t comps[4];
    int n = dst(x, &I->o[0], lhs, sizeof lhs, comps);
    if (!n) return;
    char a[4096], b[4096];
    src(x, &I->o[1], TF, C0123, k, a, sizeof a);
    src(x, &I->o[2], TF, C0123, k, b, sizeof b);
    char e[8400];
    if (n > 1) snprintf(e, sizeof e, "%s(dot(%s, %s))", TN[TF][n], a, b);
    else snprintf(e, sizeof e, "dot(%s, %s)", a, b);
    assign(x, lhs, n, TF, e, I->sat);
}

// write temp `t` (a 4-vector of type ty) to dest operand
static void put_tmp(Ctx *x, const Opnd *d, const char *t, int ty, int sat) {
    char lhs[3200]; uint8_t comps[4];
    int n = dst(x, d, lhs, sizeof lhs, comps);
    if (!n) return;
    char e[64]; char sw[5]; for (int i = 0; i < n; i++) sw[i] = XYZW[comps[i]]; sw[n] = 0;
    snprintf(e, sizeof e, "%s.%s", t, sw);
    assign(x, lhs, n, ty, e, sat);
}

static int cond(Ctx *x, const Ins *I, int k, char *out, size_t cap) {
    char c[4096];
    static const uint8_t c0[1] = { 0 };
    src(x, &I->o[k], TU, c0, 1, c, sizeof c);
    snprintf(out, cap, I->nz ? "%s != 0u" : "%s == 0u", c);
    return 1;
}

// ---- resources -----------------------------------------------------------------------------------
static int coord_n(int dim) {
    switch (dim) {
    case DXR_BUFFER: case DXR_TEX1D: return 1;
    case DXR_TEX2D: case DXR_TEX2DMS: case DXR_TEX1DARR: return 2;
    case DXR_TEX3D: case DXR_TEXCUBE: case DXR_TEX2DARR: case DXR_TEX2DMSARR: return 3;
    case DXR_TEXCUBEARR: return 4;
    }
    return 2;
}

static void tex_type(Ctx *x, int t, char *out, size_t cap) {
    int dim = x->info->tex_dim[t], dep = x->depth_tex[t];
    const char *rt = x->info->tex_ret[t] == 1 ? "int" : x->info->tex_ret[t] == 2 ? "uint" : "float";
    switch (dim) {
    case DXR_BUFFER: snprintf(out, cap, "texture_buffer<%s>", rt); break;
    case DXR_TEX1D: case DXR_TEX2D: snprintf(out, cap, dep ? "depth2d<float>" : "texture2d<%s>", rt); break;
    case DXR_TEX1DARR: case DXR_TEX2DARR: snprintf(out, cap, dep ? "depth2d_array<float>" : "texture2d_array<%s>", rt); break;
    case DXR_TEX2DMS: snprintf(out, cap, dep ? "depth2d_ms<float>" : "texture2d_ms<%s>", rt); break;
    case DXR_TEX2DMSARR: snprintf(out, cap, dep ? "depth2d_ms_array<float>" : "texture2d_ms_array<%s>", rt); break;
    case DXR_TEX3D: snprintf(out, cap, "texture3d<%s>", rt); break;
    case DXR_TEXCUBE: snprintf(out, cap, dep ? "depthcube<float>" : "texturecube<%s>", rt); break;
    case DXR_TEXCUBEARR: snprintf(out, cap, dep ? "depthcube_array<float>" : "texturecube_array<%s>", rt); break;
    default: snprintf(out, cap, "texture2d<%s>", rt); break;
    }
}

// result of a texture op `r` (float4/int4/uint4 or scalar for depth textures) -> dest, through the
// resource operand's swizzle
static void tex_result(Ctx *x, const Ins *I, const Opnd *res, const char *r, int scalar) {
    char lhs[3200]; uint8_t comps[4];
    int n = dst(x, &I->o[0], lhs, sizeof lhs, comps);
    if (!n) return;
    int t = (int)res->idx[0];
    int rty = scalar ? TF : (x->info->tex_ret[t] == 1 ? TI : x->info->tex_ret[t] == 2 ? TU : TF);
    char sw[5]; for (int i = 0; i < n; i++) sw[i] = XYZW[res->swz[comps[i]]]; sw[n] = 0;
    char e[8400];
    if (scalar) snprintf(e, sizeof e, "float4(%s).%s", r, sw);
    else snprintf(e, sizeof e, "(%s).%s", r, sw);
    assign(x, lhs, n, rty, e, I->sat);
}

static void offset_str(const Ins *I, int dim, char *out, size_t cap) {
    out[0] = 0;
    if (!I->off[0] && !I->off[1] && !I->off[2]) return;
    if (dim == DXR_TEX3D) snprintf(out, cap, ", int3(%d, %d, %d)", I->off[0], I->off[1], I->off[2]);
    else if (dim == DXR_TEX2D || dim == DXR_TEX2DARR || dim == DXR_TEX1D || dim == DXR_TEX1DARR)
        snprintf(out, cap, ", int2(%d, %d)", I->off[0], I->off[1]);
}

static void emit_sample(Ctx *x, const Ins *I) {
    const Opnd *res = &I->o[2];
    int t = (int)res->idx[0], s = (int)I->o[3].idx[0];
    if (t >= DX_MAX_SRV) { fail(x, "bad t#"); return; }
    int dim = x->info->tex_dim[t], dep = x->depth_tex[t];
    int cn = coord_n(dim);
    char c[4096], coord[4400], arr[4200] = "";
    src(x, &I->o[1], TF, C0123, cn, c, sizeof c);
    switch (dim) {
    case DXR_TEX1D: snprintf(coord, sizeof coord, "float2(%s, 0.5f)", c); break;
    case DXR_TEX1DARR: {
        char a[4096]; static const uint8_t c1[1] = { 1 }, c0[1] = { 0 };
        src(x, &I->o[1], TF, c0, 1, a, sizeof a); snprintf(coord, sizeof coord, "float2(%s, 0.5f)", a);
        src(x, &I->o[1], TF, c1, 1, a, sizeof a); snprintf(arr, sizeof arr, ", uint(rint(%s))", a);
        break;
    }
    case DXR_TEX2DARR: case DXR_TEXCUBEARR: {
        char a[4096]; int k = dim == DXR_TEX2DARR ? 2 : 3;
        src(x, &I->o[1], TF, C0123, k, a, sizeof a); snprintf(coord, sizeof coord, "%s", a);
        uint8_t ci[1] = { (uint8_t)k };
        src(x, &I->o[1], TF, ci, 1, a, sizeof a); snprintf(arr, sizeof arr, ", uint(rint(%s))", a);
        break;
    }
    default: snprintf(coord, sizeof coord, "%s", c); break;
    }
    char off[64]; offset_str(I, dim, off, sizeof off);
    if (dim == DXR_TEXCUBE || dim == DXR_TEXCUBEARR) off[0] = 0;
    char opt[8400] = "", a[4096], b[4096];
    static const uint8_t c0[1] = { 0 };
    char e[16384];
    int scalar = dep;
    switch (I->op) {
    case OP_SAMPLE: break;
    case OP_SAMPLE_B: src(x, &I->o[4], TF, c0, 1, a, sizeof a); snprintf(opt, sizeof opt, ", bias(%s)", a); break;
    case OP_SAMPLE_L: src(x, &I->o[4], TF, c0, 1, a, sizeof a); snprintf(opt, sizeof opt, ", level(%s)", a); break;
    case OP_SAMPLE_D: {
        int gn = (dim == DXR_TEX3D || dim == DXR_TEXCUBE || dim == DXR_TEXCUBEARR) ? 3 : 2;
        src(x, &I->o[4], TF, C0123, gn == 2 && (dim == DXR_TEX1D || dim == DXR_TEX1DARR) ? 1 : gn, a, sizeof a);
        src(x, &I->o[5], TF, C0123, gn == 2 && (dim == DXR_TEX1D || dim == DXR_TEX1DARR) ? 1 : gn, b, sizeof b);
        if (dim == DXR_TEX1D || dim == DXR_TEX1DARR)
            snprintf(opt, sizeof opt, ", gradient2d(float2(%s, 0.0f), float2(%s, 0.0f))", a, b);
        else snprintf(opt, sizeof opt, ", %s(%s, %s)",
                      dim == DXR_TEX3D ? "gradient3d" : (dim == DXR_TEXCUBE || dim == DXR_TEXCUBEARR) ? "gradientcube" : "gradient2d", a, b);
        break;
    }
    case OP_GATHER4: case OP_GATHER4_C: {
        // D3D and Metal return the four texels in the same order; the resource swizzle's first select picks the channel
        int cube = dim == DXR_TEXCUBE || dim == DXR_TEXCUBEARR;
        if (dim != DXR_TEX2D && dim != DXR_TEX2DARR && !cube) { fail(x, "gather4 on texture dimension %d", dim); return; }
        char go[80]; snprintf(go, sizeof go, "%s", off[0] ? off : cube ? "" : ", int2(0)");
        if (I->op == OP_GATHER4_C) {
            if (!dep) { fail(x, "gather4_c on non-depth t%d", t); return; }
            src(x, &I->o[4], TF, c0, 1, a, sizeof a);
            snprintf(e, sizeof e, "t%d.gather_compare(s%d, %s%s, %s%s)", t, s, coord, arr, a, off);
        } else if (dep) snprintf(e, sizeof e, "t%d.gather(s%d, %s%s%s)", t, s, coord, arr, off);
        else snprintf(e, sizeof e, "t%d.gather(s%d, %s%s%s, component::%c)", t, s, coord, arr, go, XYZW[res->swz[0] & 3]);
        Opnd id = *res; for (int k = 0; k < 4; k++) id.swz[k] = (uint8_t)k;
        tex_result(x, I, &id, e, 0);
        return;
    }
    case OP_SAMPLE_C: case OP_SAMPLE_C_LZ:
        src(x, &I->o[4], TF, c0, 1, a, sizeof a);
        if (!dep) { fail(x, "sample_c on non-depth t%d", t); return; }
        snprintf(e, sizeof e, "t%d.sample_compare(s%d, %s%s, %s%s%s)", t, s, coord, arr, a,
                 I->op == OP_SAMPLE_C_LZ ? ", level(0)" : "", off);
        tex_result(x, I, res, e, 1);
        return;
    }
    snprintf(e, sizeof e, "t%d.sample(s%d, %s%s%s%s)", t, s, coord, arr, opt, off);
    tex_result(x, I, res, e, scalar);
}

static void emit_ld(Ctx *x, const Ins *I) {
    const Opnd *res = &I->o[2];
    int t = (int)res->idx[0];
    if (t >= DX_MAX_SRV) { fail(x, "bad t#"); return; }
    int dim = x->info->tex_dim[t], dep = x->depth_tex[t];
    char c[4096], e[16384];
    src(x, &I->o[1], TI, C0123, 4, c, sizeof c);
    char cv[4200];
    snprintf(cv, sizeof cv, "(%s + int4(%d, %d, %d, 0))", c, I->off[0], I->off[1], I->off[2]);
    if (!I->off[0] && !I->off[1] && !I->off[2]) snprintf(cv, sizeof cv, "%s", c);
    char smp[4096] = "0";
    static const uint8_t c0[1] = { 0 };
    if (I->op == OP_LD_MS) src(x, &I->o[3], TI, c0, 1, smp, sizeof smp);
    switch (dim) {
    case DXR_BUFFER: snprintf(e, sizeof e, "t%d.read(uint(%s.x))", t, cv); break;
    case DXR_TEX1D: snprintf(e, sizeof e, "t%d.read(uint2(uint(%s.x), 0u), uint(%s.y))", t, cv, cv); break;
    case DXR_TEX1DARR: snprintf(e, sizeof e, "t%d.read(uint2(uint(%s.x), 0u), uint(%s.y), uint(%s.z))", t, cv, cv, cv); break;
    case DXR_TEX2D: snprintf(e, sizeof e, "t%d.read(uint2(%s.xy), uint(%s.w))", t, cv, cv); break;
    case DXR_TEX2DARR: snprintf(e, sizeof e, "t%d.read(uint2(%s.xy), uint(%s.z), uint(%s.w))", t, cv, cv, cv); break;
    case DXR_TEX3D: snprintf(e, sizeof e, "t%d.read(uint3(%s.xyz), uint(%s.w))", t, cv, cv); break;
    case DXR_TEX2DMS: snprintf(e, sizeof e, "t%d.read(uint2(%s.xy), uint(%s))", t, cv, smp); break;
    case DXR_TEX2DMSARR: snprintf(e, sizeof e, "t%d.read(uint2(%s.xy), uint(%s.z), uint(%s))", t, cv, cv, smp); break;
    default: fail(x, "ld on resource dim %d", dim); return;
    }
    tex_result(x, I, res, e, dep);
}

static void emit_resinfo(Ctx *x, const Ins *I) {
    const Opnd *res = &I->o[2];
    int t = (int)res->idx[0];
    if (t >= DX_MAX_SRV) { fail(x, "bad t#"); return; }
    int dim = x->info->tex_dim[t];
    char m[4096], e[8400];
    static const uint8_t c0[1] = { 0 };
    src(x, &I->o[1], TU, c0, 1, m, sizeof m);
    switch (dim) {
    case DXR_TEX1D: case DXR_TEX2D: case DXR_TEXCUBE:
        snprintf(e, sizeof e, "uint4(t%d.get_width(%s), t%d.get_height(%s), 0u, t%d.get_num_mip_levels())", t, m, t, m, t); break;
    case DXR_TEX1DARR: case DXR_TEX2DARR: case DXR_TEXCUBEARR:
        snprintf(e, sizeof e, "uint4(t%d.get_width(%s), t%d.get_height(%s), t%d.get_array_size(), t%d.get_num_mip_levels())", t, m, t, m, t, t); break;
    case DXR_TEX3D:
        snprintf(e, sizeof e, "uint4(t%d.get_width(%s), t%d.get_height(%s), t%d.get_depth(%s), t%d.get_num_mip_levels())", t, m, t, m, t, m, t); break;
    case DXR_TEX2DMS:
        snprintf(e, sizeof e, "uint4(t%d.get_width(), t%d.get_height(), 0u, 1u)", t, t); break;
    case DXR_BUFFER:
        snprintf(e, sizeof e, "uint4(t%d.get_width(), 0u, 0u, 0u)", t); break;
    default: fail(x, "resinfo dim %d", dim); return;
    }
    int rt = (I->tok >> 11) & 3;
    char lhs[3200]; uint8_t comps[4];
    int n = dst(x, &I->o[0], lhs, sizeof lhs, comps);
    if (!n) return;
    char sw[5]; for (int i = 0; i < n; i++) sw[i] = XYZW[res->swz[comps[i]]]; sw[n] = 0;
    char f[8600];
    if (rt == 2) { snprintf(f, sizeof f, "(%s).%s", e, sw); assign(x, lhs, n, TU, f, 0); }
    else if (rt == 1) { snprintf(f, sizeof f, "(1.0f / float4(%s)).%s", e, sw); assign(x, lhs, n, TF, f, I->sat); }
    else { snprintf(f, sizeof f, "float4(%s).%s", e, sw); assign(x, lhs, n, TF, f, I->sat); }
}

// ---- code generation -----------------------------------------------------------------------------
static void epilogue(Ctx *x) {
    DxInfo *info = x->info;
    if (info->stage == DX_VS && x->mode == DX_MODE_VS_KERNEL) {
        for (int r = 0; r < 32; r++) if ((x->out_decl | (info->pos_reg >= 0 ? 1u << info->pos_reg : 0u)) >> r & 1)
            line(x, "if (%du < ins) vsout[tid * ins + %du] = o%d;", r, r, r);
        line(x, "return;");
    } else if (info->stage == DX_VS || info->stage == DX_DS) {
        line(x, "VOut out;");
        if (info->pos_reg >= 0) line(x, "out.pos = o%d;", info->pos_reg);
        else line(x, "out.pos = float4(0.0f);");
        for (int r = 0; r < 32; r++) {
            if (r == info->pos_reg) continue;
            if (info->out_regs >> r & 1) line(x, "out.r%d = o%d;", r, r);
            else if (x->extra_out >> r & 1) line(x, "out.r%d = float4(0.0f);", r);
        }
        for (int k = 0; k < x->nclip; k++) line(x, "out.clip[%d] = o%d.%c;", k, x->clip_reg[k], XYZW[x->clip_comp[k]]);
        line(x, "return out;");
    } else if (info->stage == DX_PS) {
        int any = info->out_regs || x->odepth || x->omask;
        if (!any) { line(x, "return;"); return; }
        line(x, "POut out;");
        for (int r = 0; r < 8; r++) if (info->out_regs >> r & 1) {
            int comp = 3;
            for (int i = 0; i < info->n_out; i++) if (info->out[i].reg == r && info->out[i].sv == DXSV_TARGET) comp = info->out[i].comp;
            if (comp == 1) line(x, "out.c%d = as_type<uint4>(o%d);", r, r);
            else if (comp == 2) line(x, "out.c%d = as_type<int4>(o%d);", r, r);
            else line(x, "out.c%d = o%d;", r, r);
        }
        if (x->odepth) line(x, "out.depth = oDepth;");
        if (x->omask) line(x, "out.mask = as_type<uint>(oMask);");
        line(x, "return out;");
    }
}

static void body_range(Ctx *x, int from, int to);
static void body(Ctx *x) { body_range(x, 0, x->nins); }
static void body_range(Ctx *x, int from, int to) {
    char a[4096], b[4096], c[4096];
    for (int i = from; i < to && !x->failed; i++) {
        const Ins *I = &x->ins[i];
        switch (I->op) {
        case OP_ADD: alu(x, I, TF, "FF", "$1 + $2"); break;
        case OP_MUL: alu(x, I, TF, "FF", "$1 * $2"); break;
        case OP_MAD: alu(x, I, TF, "FFF", "$1 * $2 + $3"); break;
        case OP_DIV: alu(x, I, TF, "FF", "$1 / $2"); break;
        case OP_MIN: alu(x, I, TF, "FF", "fmin($1, $2)"); break;
        case OP_MAX: alu(x, I, TF, "FF", "fmax($1, $2)"); break;
        case OP_MOV: alu(x, I, TF, "F", "$1"); break;
        case OP_MOVC: alu(x, I, TF, "UFF", "select($3, $2, $1 != 0u)"); break;
        case OP_EXP: alu(x, I, TF, "F", "exp2($1)"); break;
        case OP_LOG: alu(x, I, TF, "F", "log2($1)"); break;
        case OP_FRC: alu(x, I, TF, "F", "fract($1)"); break;
        case OP_RSQ: alu(x, I, TF, "F", "rsqrt($1)"); break;
        case OP_SQRT: alu(x, I, TF, "F", "sqrt($1)"); break;
        case OP_RCP: alu(x, I, TF, "F", "(1.0f / $1)"); break;
        case OP_ROUND_NE: alu(x, I, TF, "F", "rint($1)"); break;
        case OP_ROUND_NI: alu(x, I, TF, "F", "floor($1)"); break;
        case OP_ROUND_PI: alu(x, I, TF, "F", "ceil($1)"); break;
        case OP_ROUND_Z: alu(x, I, TF, "F", "trunc($1)"); break;
        case OP_EQ: alu(x, I, TF, "FF", "dxm($1 == $2)"); break;
        case OP_NE: alu(x, I, TF, "FF", "dxm($1 != $2)"); break;
        case OP_LT: alu(x, I, TF, "FF", "dxm($1 < $2)"); break;
        case OP_GE: alu(x, I, TF, "FF", "dxm($1 >= $2)"); break;
        case OP_IEQ: alu(x, I, TF, "UU", "dxm($1 == $2)"); break;
        case OP_INE: alu(x, I, TF, "UU", "dxm($1 != $2)"); break;
        case OP_ILT: alu(x, I, TF, "II", "dxm($1 < $2)"); break;
        case OP_IGE: alu(x, I, TF, "II", "dxm($1 >= $2)"); break;
        case OP_ULT: alu(x, I, TF, "UU", "dxm($1 < $2)"); break;
        case OP_UGE: alu(x, I, TF, "UU", "dxm($1 >= $2)"); break;
        case OP_AND: alu(x, I, TU, "UU", "$1 & $2"); break;
        case OP_OR: alu(x, I, TU, "UU", "$1 | $2"); break;
        case OP_XOR: alu(x, I, TU, "UU", "$1 ^ $2"); break;
        case OP_NOT: alu(x, I, TU, "U", "~$1"); break;
        case OP_IADD: alu(x, I, TU, "UU", "$1 + $2"); break;
        case OP_IMAD: case OP_UMAD: alu(x, I, TU, "UUU", "$1 * $2 + $3"); break;
        case OP_INEG: alu(x, I, TU, "U", "(0u - $1)"); break;
        case OP_ISHL: alu(x, I, TU, "UU", "$1 << ($2 & 31u)"); break;
        case OP_USHR: alu(x, I, TU, "UU", "$1 >> ($2 & 31u)"); break;
        case OP_ISHR: alu(x, I, TI, "II", "$1 >> ($2 & 31)"); break;
        case OP_IMAX: alu(x, I, TI, "II", "max($1, $2)"); break;
        case OP_IMIN: alu(x, I, TI, "II", "min($1, $2)"); break;
        case OP_UMAX: alu(x, I, TU, "UU", "max($1, $2)"); break;
        case OP_UMIN: alu(x, I, TU, "UU", "min($1, $2)"); break;
        case OP_ITOF: alu(x, I, TF, "I", "$F($1)"); break;
        case OP_UTOF: alu(x, I, TF, "U", "$F($1)"); break;
        case OP_FTOI: alu(x, I, TI, "F", "$I($1)"); break;
        case OP_FTOU: alu(x, I, TU, "F", "$U($1)"); break;
        case OP_F32TOF16: alu(x, I, TU, "F", "$U(as_type<$S>($H($1)))"); break;
        case OP_F16TOF32: alu(x, I, TF, "U", "$F(as_type<$H>($S($1)))"); break;
        case OP_COUNTBITS: alu(x, I, TU, "U", "popcount($1)"); break;
        case OP_FIRSTBIT_LO: alu(x, I, TU, "U", "select(ctz($1), $U(~0u), $1 == 0u)"); break;
        case OP_FIRSTBIT_HI: alu(x, I, TU, "U", "select(clz($1), $U(~0u), $1 == 0u)"); break;
        case OP_FIRSTBIT_SHI: alu(x, I, TU, "I", "select($U(clz(select($1, ~$1, $1 < 0))), $U(~0u), $1 == 0 || $1 == -1)"); break;
        case OP_UBFE: alu(x, I, TU, "UUU", "dx_ubfe($1, $2, $3)"); break;
        case OP_IBFE: alu(x, I, TI, "UUI", "dx_ibfe($1, $2, $3)"); break;
        case OP_BFREV: alu(x, I, TU, "U", "reverse_bits($1)"); break;
        case OP_DERIV_RTX: case OP_DERIV_RTX_COARSE: case OP_DERIV_RTX_FINE: alu(x, I, TF, "F", "dfdx($1)"); break;
        case OP_DERIV_RTY: case OP_DERIV_RTY_COARSE: case OP_DERIV_RTY_FINE: alu(x, I, TF, "F", "dfdy($1)"); break;
        case OP_EVAL_SAMPLE_INDEX: case OP_EVAL_CENTROID: case OP_EVAL_SNAPPED: alu(x, I, TF, "F", "$1"); break;
        case OP_DP2: dot(x, I, 2); break;
        case OP_DP3: dot(x, I, 3); break;
        case OP_DP4: dot(x, I, 4); break;
        case OP_BFI: {
            char lhs[3200]; uint8_t comps[4]; int n = dst(x, &I->o[0], lhs, sizeof lhs, comps);
            if (!n) break;
            char d[4096];
            src(x, &I->o[1], TU, comps, n, a, sizeof a); src(x, &I->o[2], TU, comps, n, b, sizeof b);
            src(x, &I->o[3], TU, comps, n, c, sizeof c); src(x, &I->o[4], TU, comps, n, d, sizeof d);
            char e[17000]; snprintf(e, sizeof e, "dx_bfi(%s, %s, %s, %s)", a, b, c, d);
            assign(x, lhs, n, TU, e, 0);
            break;
        }
        case OP_SINCOS:
            src(x, &I->o[2], TF, C0123, 4, a, sizeof a);
            line(x, "{ float4 _t = %s; float4 _s = sin(_t), _c = cos(_t);", a);
            x->ind++;
            put_tmp(x, &I->o[0], "_s", TF, I->sat);
            put_tmp(x, &I->o[1], "_c", TF, I->sat);
            x->ind--; line(x, "}");
            break;
        case OP_UDIV:
            src(x, &I->o[2], TU, C0123, 4, a, sizeof a); src(x, &I->o[3], TU, C0123, 4, b, sizeof b);
            line(x, "{ uint4 _a = %s, _b = %s; uint4 _q = select(_a / _b, uint4(~0u), _b == 0u), _r = select(_a %% _b, uint4(~0u), _b == 0u);", a, b);
            x->ind++;
            put_tmp(x, &I->o[0], "_q", TU, 0);
            put_tmp(x, &I->o[1], "_r", TU, 0);
            x->ind--; line(x, "}");
            break;
        case OP_IMUL: case OP_UMUL: {
            const char *T = I->op == OP_IMUL ? "int4" : "uint4";
            int ty = I->op == OP_IMUL ? TI : TU;
            src(x, &I->o[2], ty, C0123, 4, a, sizeof a); src(x, &I->o[3], ty, C0123, 4, b, sizeof b);
            line(x, "{ %s _a = %s, _b = %s; %s _h = mulhi(_a, _b); uint4 _l = as_type<uint4>(_a) * as_type<uint4>(_b);", T, a, b, T);
            x->ind++;
            put_tmp(x, &I->o[0], "_h", ty, 0);
            put_tmp(x, &I->o[1], "_l", TU, 0);
            x->ind--; line(x, "}");
            break;
        }
        case OP_SWAPC:
            src(x, &I->o[2], TU, C0123, 4, a, sizeof a); src(x, &I->o[3], TF, C0123, 4, b, sizeof b);
            src(x, &I->o[4], TF, C0123, 4, c, sizeof c);
            line(x, "{ bool4 _c = %s != 0u; float4 _a = %s, _b = %s; float4 _x = select(_a, _b, _c), _y = select(_b, _a, _c);", a, b, c);
            x->ind++;
            put_tmp(x, &I->o[0], "_x", TF, 0);
            put_tmp(x, &I->o[1], "_y", TF, 0);
            x->ind--; line(x, "}");
            break;
        case OP_SAMPLE: case OP_SAMPLE_B: case OP_SAMPLE_L: case OP_SAMPLE_D: case OP_SAMPLE_C: case OP_SAMPLE_C_LZ:
        case OP_GATHER4: case OP_GATHER4_C:
            emit_sample(x, I); break;
        case OP_LD: case OP_LD_MS: emit_ld(x, I); break;
        case OP_RESINFO: emit_resinfo(x, I); break;
        case OP_SAMPLE_INFO: {
            char lhs[3200]; uint8_t comps[4]; int n = dst(x, &I->o[0], lhs, sizeof lhs, comps);
            if (!n) break;
            const char *v = "1u";
            char t[64];
            if (I->o[1].type == OT_RESOURCE) { snprintf(t, sizeof t, "t%u.get_num_samples()", I->o[1].idx[0]); v = t; }
            char e[256];
            if ((I->tok >> 11) & 1) { snprintf(e, sizeof e, "%s(%s)", TN[TU][n], v); assign(x, lhs, n, TU, e, 0); }
            else { snprintf(e, sizeof e, "%s(float(%s))", TN[TF][n], v); assign(x, lhs, n, TF, e, 0); }
            break;
        }
        case OP_IF: cond(x, I, 0, a, sizeof a); line(x, "if (%s) {", a); x->ind++; break;
        case OP_ELSE: x->ind--; line(x, "} else {"); x->ind++; break;
        case OP_ENDIF: x->ind--; line(x, "}"); break;
        case OP_LOOP:   // capped: a runaway loop must not hang the GPU (D3D drivers time such shaders out too)
            line(x, "for (uint _lc%d = 0u; _lc%d < 4096u; _lc%d++) {", x->ind, x->ind, x->ind); x->ind++; break;
        case OP_ENDLOOP: x->ind--; line(x, "}"); break;
        case OP_BREAK: line(x, "break;"); break;
        case OP_BREAKC: cond(x, I, 0, a, sizeof a); line(x, "if (%s) break;", a); break;
        case OP_CONTINUE: line(x, "continue;"); break;
        case OP_CONTINUEC: cond(x, I, 0, a, sizeof a); line(x, "if (%s) continue;", a); break;
        case OP_SWITCH: {
            static const uint8_t c0[1] = { 0 };
            src(x, &I->o[0], TI, c0, 1, a, sizeof a); line(x, "switch (%s) {", a); x->ind++; break;
        }
        case OP_CASE: line(x, "case %d:", (int)I->o[0].imm[0]); break;
        case OP_DEFAULT: line(x, "default:"); break;
        case OP_ENDSWITCH: x->ind--; line(x, "}"); break;
        case OP_DISCARD: cond(x, I, 0, a, sizeof a); line(x, "if (%s) discard_fragment();", a); break;
        case OP_RET:
            if (x->info->stage == DX_HS) { if (x->ind != x->base_ind || i != to - 1) fail(x, "ret inside a hull shader phase"); break; }
            if (x->ind == 0 && i == to - 1) { epilogue(x); break; }
            line(x, "{"); x->ind++; epilogue(x); x->ind--; line(x, "}");
            break;
        case OP_RETC:
            cond(x, I, 0, a, sizeof a); line(x, "if (%s) {", a); x->ind++; epilogue(x); x->ind--; line(x, "}");
            break;
        case OP_NOP: case OP_LABEL: break;
        case OP_HS_DECLS: case OP_HS_CONTROL_POINT_PHASE: case OP_HS_FORK_PHASE: case OP_HS_JOIN_PHASE: break;
        default:
            fail(x, "unsupported opcode %d", I->op);
        }
    }
}

static const char *PRELUDE =
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "static inline float dxm(bool c) { return as_type<float>(c ? ~0u : 0u); }\n"
    "static inline float2 dxm(bool2 c) { return as_type<float2>(select(uint2(0u), uint2(~0u), c)); }\n"
    "static inline float3 dxm(bool3 c) { return as_type<float3>(select(uint3(0u), uint3(~0u), c)); }\n"
    "static inline float4 dxm(bool4 c) { return as_type<float4>(select(uint4(0u), uint4(~0u), c)); }\n"
    "template<typename T> static inline T dx_ubfe(T w, T o, T v) { w &= 31u; o &= 31u;\n"
    "  return select(select((v << (32u - w - o)) >> (32u - w), v >> o, w + o >= 32u), T(0u), w == 0u); }\n"
    "template<typename U, typename T> static inline T dx_ibfe(U w, U o, T v) { w &= 31u; o &= 31u;\n"
    "  return select(select((v << T(32u - w - o)) >> T(32u - w), v >> T(o), w + o >= 32u), T(0), w == 0u); }\n"
    "template<typename T> static inline T dx_bfi(T w, T o, T a, T b) { w &= 31u; o &= 31u;\n"
    "  T m = ((T(1u) << w) - 1u) << o; return ((a << o) & m) | (b & ~m); }\n";

static const char *interp_attr(int m) {
    switch (m) {
    case 1: return " [[flat]]";
    case 3: return " [[centroid_perspective]]";
    case 4: return " [[center_no_perspective]]";
    case 5: return " [[centroid_no_perspective]]";
    case 6: return " [[sample_perspective]]";
    case 7: return " [[sample_no_perspective]]";
    default: return "";
    }
}

static void resources_params(Ctx *x, Str *p) {
    DxInfo *info = x->info;
    for (int i = 0; i < 14; i++) if (info->cbs >> i & 1) sput(p, ",\n  constant float4 *cb%d [[buffer(%d)]]", i, i);
    for (int t = 0; t < DX_MAX_SRV; t++) if (info->tex_dim[t]) {
        char ty[64]; tex_type(x, t, ty, sizeof ty);
        sput(p, ",\n  %s t%d [[texture(%d)]]", ty, t, t);
    }
    for (int s = 0; s < 16; s++) if (info->samplers >> s & 1) sput(p, ",\n  sampler s%d [[sampler(%d)]]", s, s);
}

static void locals(Ctx *x) {
    if (x->ntemps) {
        Str t = { 0 };
        for (int i = 0; i < x->ntemps; i++) sput(&t, "%sr%d = 0.0f", i ? ", " : "", i);
        line(x, "float4 %s;", t.buf);
        free(t.buf);
    }
    for (int i = 0; i < 64; i++) if (x->xsize[i]) line(x, "float4 x%d[%u] = {};", i, x->xsize[i]);
}

static int prepare(Ctx *x, const void *dxbc, size_t len) {
    const uint8_t *b = dxbc;
    uint32_t cl;
    const uint8_t *code = chunk(b, len, "SHEX", &cl);
    if (!code) code = chunk(b, len, "SHDR", &cl);
    if (!code) { fail(x, "no SHEX/SHDR chunk"); return 0; }
    DxInfo *info = x->info;
    memset(info, 0, sizeof *info);
    info->pos_reg = -1;
    const uint8_t *s;
    if ((s = chunk(b, len, "ISGN", &cl))) info->n_in = parse_sig(s, cl, 6, info->in, 32);
    if ((s = chunk(b, len, "OSGN", &cl))) info->n_out = parse_sig(s, cl, 6, info->out, 32);
    else if ((s = chunk(b, len, "OSG5", &cl))) info->n_out = parse_sig(s, cl, 7, info->out, 32);
    if (!chunk(b, len, "SHEX", &cl)) chunk(b, len, "SHDR", &cl);
    if (!decode(x, (const uint32_t *)(const void *)code, cl / 4)) return 0;
    info->in_regs = x->in_decl;
    if (info->stage == DX_VS || info->stage == DX_DS) {
        for (int r = 0; r < 32; r++)
            if ((x->out_decl >> r & 1) && (x->out_plain[r] || r == info->pos_reg)) info->out_regs |= 1u << r;
    } else info->out_regs = x->out_decl;
    for (int i = 0; i < x->nins; i++) {
        const Ins *I = &x->ins[i];
        if ((I->op == OP_SAMPLE_C || I->op == OP_SAMPLE_C_LZ || I->op == OP_GATHER4_C || I->op == OP_GATHER4_PO_C) &&
            I->o[2].idx[0] < DX_MAX_SRV)
            x->depth_tex[I->o[2].idx[0]] = 1;
    }
    return 1;
}

static void emit_icb(Ctx *x) {
    if (!x->icb) return;
    Str *o = &x->s;
    sput(o, "constant uint4 icb[%d] = {", (x->nicb + 3) / 4);
    for (int i = 0; i < (x->nicb + 3) / 4; i++)
        sput(o, "%s{%uu, %uu, %uu, %uu}", i ? ", " : "", x->icb[4 * i], 4 * i + 1 < x->nicb ? x->icb[4 * i + 1] : 0,
             4 * i + 2 < x->nicb ? x->icb[4 * i + 2] : 0, 4 * i + 3 < x->nicb ? x->icb[4 * i + 3] : 0);
    sput(o, "};\n");
}

static void gen_vs(Ctx *x) {
    DxInfo *info = x->info;
    Str *o = &x->s;
    // inputs
    int any_in = 0;
    sput(o, "struct VIn {\n");
    for (int r = 0; r < 32; r++) if ((x->in_decl >> r & 1) && !x->in_sv[r]) {
        int comp = 3;
        for (int i = 0; i < info->n_in; i++) if (info->in[i].reg == r) comp = info->in[i].comp;
        sput(o, "  %s v%d [[attribute(%d)]];\n", comp == 1 ? "uint4" : comp == 2 ? "int4" : "float4", r, r);
        any_in = 1;
    }
    if (!any_in) sput(o, "  float4 unused_;\n");
    sput(o, "};\nstruct VOut {\n  float4 pos [[position]];\n");
    for (int r = 0; r < 32; r++) if (r != info->pos_reg && ((info->out_regs | x->extra_out) >> r & 1))
        sput(o, "  float4 r%d [[user(r%d)]];\n", r, r);
    if (x->nclip) sput(o, "  float clip [[clip_distance]] [%d];\n", x->nclip);
    sput(o, "};\n");
    emit_icb(x);
    sput(o, "\nvertex VOut main0(");
    Str p = { 0 };
    sput(&p, "%s", any_in ? "VIn in [[stage_in]]" : x->use_vid ? "uint vid [[vertex_id]]" : "uint vid_ [[vertex_id]]");
    resources_params(x, &p);
    if (x->use_vid && any_in) sput(&p, ",\n  uint vid [[vertex_id]]");
    if (x->use_iid) sput(&p, ",\n  uint iid [[instance_id]], uint biid [[base_instance]]");
    sput(o, "%s) {\n", p.buf ? p.buf : "");
    free(p.buf);
    for (int r = 0; r < 32; r++) if (x->in_decl >> r & 1) {
        if (x->in_sv[r] == DXSV_VERTEXID) line(x, "float4 v%d = float4(as_type<float>(vid), 0.0f, 0.0f, 0.0f);", r);
        else if (x->in_sv[r] == DXSV_INSTANCEID) line(x, "float4 v%d = float4(as_type<float>(iid - biid), 0.0f, 0.0f, 0.0f);", r);
        else if (x->in_sv[r]) line(x, "float4 v%d = 0.0f;", r);
        else {
            int comp = 3;
            for (int i = 0; i < info->n_in; i++) if (info->in[i].reg == r) comp = info->in[i].comp;
            if (comp == 3) line(x, "float4 v%d = in.v%d;", r, r);
            else line(x, "float4 v%d = as_type<float4>(in.v%d);", r, r);
        }
    }
    for (int r = 0; r < 32; r++) if (x->out_decl >> r & 1) line(x, "float4 o%d = 0.0f;", r);
    if (info->pos_reg >= 0 && !(x->out_decl >> info->pos_reg & 1)) line(x, "float4 o%d = 0.0f;", info->pos_reg);
    locals(x);
    body(x);
    sput(o, "}\n");
}

static void gen_ps(Ctx *x) {
    DxInfo *info = x->info;
    Str *o = &x->s;
    sput(o, "struct PIn {\n  float4 pos [[position]];\n");
    for (int r = 0; r < 32; r++) if ((x->in_decl >> r & 1) && !x->in_sv[r])
        sput(o, "  float4 r%d [[user(r%d)]]%s;\n", r, r, interp_attr(x->in_interp[r]));
    sput(o, "};\n");
    int any = info->out_regs || x->odepth || x->omask;
    if (any) {
        sput(o, "struct POut {\n");
        for (int r = 0; r < 8; r++) if (info->out_regs >> r & 1) {
            int comp = 3;
            for (int i = 0; i < info->n_out; i++) if (info->out[i].reg == r && info->out[i].sv == DXSV_TARGET) comp = info->out[i].comp;
            sput(o, "  %s c%d [[color(%d)]];\n", comp == 1 ? "uint4" : comp == 2 ? "int4" : "float4", r, r);
        }
        if (x->odepth) sput(o, "  float depth [[depth(any)]];\n");
        if (x->omask) sput(o, "  uint mask [[sample_mask]];\n");
        sput(o, "};\n");
    }
    emit_icb(x);
    sput(o, "\nfragment %s main0(", any ? "POut" : "void");
    Str p = { 0 };
    sput(&p, "PIn in [[stage_in]]");
    resources_params(x, &p);
    if (x->use_ff) sput(&p, ",\n  bool ff [[front_facing]]");
    if (x->use_sid) sput(&p, ",\n  uint sid [[sample_id]]");
    if (x->use_prim) sput(&p, ",\n  uint prim [[primitive_id]]");
    if (x->use_cov) sput(&p, ",\n  uint cov [[sample_mask]]");
    sput(o, "%s) {\n", p.buf);
    free(p.buf);
    for (int r = 0; r < 32; r++) if (x->in_decl >> r & 1) {
        if (!x->in_sv[r]) { line(x, "float4 v%d = in.r%d;", r, r); continue; }
        line(x, "float4 v%d = 0.0f;", r);
        int m = x->in_svmask[r] ? x->in_svmask[r] : 1;
        for (int c = 0; c < 4; c++) if (m >> c & 1) {
            switch (x->in_sv[r]) {
            case DXSV_POSITION: line(x, "v%d.%c = %s;", r, XYZW[c], c == 3 ? "1.0f / in.pos.w" : (c == 0 ? "in.pos.x" : c == 1 ? "in.pos.y" : "in.pos.z")); break;
            case DXSV_FRONTFACE: line(x, "v%d.%c = as_type<float>(ff ? ~0u : 0u);", r, XYZW[c]); break;
            case DXSV_SAMPLEINDEX: line(x, "v%d.%c = as_type<float>(sid);", r, XYZW[c]); break;
            case DXSV_PRIMID: line(x, "v%d.%c = as_type<float>(prim);", r, XYZW[c]); break;
            default: break;
            }
        }
    }
    if (x->use_prim) line(x, "float vPrim = as_type<float>(prim);");
    if (x->use_cov) line(x, "float vCoverage = as_type<float>(cov);");
    for (int r = 0; r < 8; r++) if (info->out_regs >> r & 1) line(x, "float4 o%d = 0.0f;", r);
    if (x->odepth) line(x, "float oDepth = 0.0f;");
    if (x->omask) line(x, "float oMask = as_type<float>(~0u);");
    locals(x);
    body(x);
    sput(o, "}\n");
}


// ---- tessellation ----------------------------------------------------------------------------------
// Buffer layout shared with the host (all float4 registers):
//   VS kernel: thread t computes vertex (first + t); vsout[t * ins + r] = o#r.   buffer(14) params, buffer(15) vsout
//   HS kernel: thread = patch. Input control point k of patch p is vertex cpi[k] = index(p * NCP + k) - first.
//     cpo[(p * OCP + j) * ocs + r] = control point j's o#r; pco[p * pcs + r] = patch constant o#r;
//     tf[p] = half4(edge0, edge1, edge2, inside) (MTLTriangleTessellationFactorsHalf).
//     buffer(14) params: [0] = (npatch, ins, ocs, pcs), [1] = (first index position, first vertex, 32-bit indices, indexed)
//     buffer(15) vsout, (16) cpo, (17) pco, (18) tf, (19) index buffer (uint words)
//   DS (post-tessellation vertex function): buffer(14) params [0] = (_, _, ocs, pcs), (16) cpo, (17) pco.
static void gen_vs_kernel(Ctx *x) {
    DxInfo *info = x->info;
    Str *o = &x->s;
    int any_in = 0;
    sput(o, "struct VIn {\n");
    for (int r = 0; r < 32; r++) if ((x->in_decl >> r & 1) && !x->in_sv[r]) {
        int comp = 3;
        for (int i = 0; i < info->n_in; i++) if (info->in[i].reg == r) comp = info->in[i].comp;
        sput(o, "  %s v%d [[attribute(%d)]];\n", comp == 1 ? "uint4" : comp == 2 ? "int4" : "float4", r, r);
        any_in = 1;
    }
    if (!any_in) sput(o, "  float4 unused_;\n");
    sput(o, "};\n");
    emit_icb(x);
    sput(o, "\nkernel void main0(%s", any_in ? "VIn in [[stage_in]], " : "");
    Str p = { 0 };
    sput(&p, "uint tid [[thread_position_in_grid]]");
    resources_params(x, &p);
    sput(&p, ",\n  constant uint4 *kp [[buffer(14)]],\n  device float4 *vsout [[buffer(15)]]");
    sput(o, "%s) {\n", p.buf);
    free(p.buf);
    line(x, "if (tid >= kp[0].x) return;");
    line(x, "uint ins = kp[0].y;");
    for (int r = 0; r < 32; r++) if (x->in_decl >> r & 1) {
        if (x->in_sv[r] == DXSV_VERTEXID) line(x, "float4 v%d = float4(as_type<float>(tid + kp[0].z), 0.0f, 0.0f, 0.0f);", r);
        else if (x->in_sv[r]) line(x, "float4 v%d = 0.0f;", r);
        else {
            int comp = 3;
            for (int i = 0; i < info->n_in; i++) if (info->in[i].reg == r) comp = info->in[i].comp;
            if (comp == 3) line(x, "float4 v%d = in.v%d;", r, r);
            else line(x, "float4 v%d = as_type<float4>(in.v%d);", r, r);
        }
    }
    for (int r = 0; r < 32; r++) if (x->out_decl >> r & 1) line(x, "float4 o%d = 0.0f;", r);
    if (info->pos_reg >= 0 && !(x->out_decl >> info->pos_reg & 1)) line(x, "float4 o%d = 0.0f;", info->pos_reg);
    locals(x);
    body(x);
    sput(o, "}\n");
}

static void gen_hs(Ctx *x) {
    DxInfo *info = x->info;
    Str *o = &x->s;
    int ncp = info->in_cp ? info->in_cp : 3, ocp = info->out_cp ? info->out_cp : ncp;
    if (info->tess_domain != 2) { fail(x, "hull shader domain %d (only triangles supported)", info->tess_domain); return; }
    for (int k = 0; k < 4; k++) if (x->tf_reg[k] < 0) { fail(x, "hull shader without tri tess factor %d", k); return; }
    // phase boundaries
    int cp_from = -1, cp_to = -1, nph = 0, ph_from[16], ph_to[16];
    for (int i = 0; i < x->nins; i++) {
        int op = x->ins[i].op;
        if (op != OP_HS_CONTROL_POINT_PHASE && op != OP_HS_FORK_PHASE && op != OP_HS_JOIN_PHASE) continue;
        int e = i + 1;
        while (e < x->nins && x->ins[e].op != OP_HS_CONTROL_POINT_PHASE && x->ins[e].op != OP_HS_FORK_PHASE && x->ins[e].op != OP_HS_JOIN_PHASE) e++;
        if (op == OP_HS_CONTROL_POINT_PHASE) { cp_from = i + 1; cp_to = e; }
        else if (nph < 16) { ph_from[nph] = i + 1; ph_to[nph++] = e; }
    }
    emit_icb(x);
    sput(o, "\nkernel void main0(");
    Str p = { 0 };
    sput(&p, "uint pid [[thread_position_in_grid]]");
    resources_params(x, &p);
    sput(&p, ",\n  constant uint4 *kp [[buffer(14)]],\n  device const float4 *vsout [[buffer(15)]],\n  device float4 *cpo [[buffer(16)]],"
             "\n  device float4 *pco [[buffer(17)]],\n  device half4 *tf [[buffer(18)]],\n  device const uint *ib [[buffer(19)]]");
    sput(o, "%s) {\n", p.buf);
    free(p.buf);
    line(x, "if (pid >= kp[0].x) return;");
    line(x, "uint ins = kp[0].y, ocs = kp[0].z, pcs = kp[0].w;");
    line(x, "uint cpi[%d];", ncp);
    line(x, "for (uint k = 0u; k < %du; k++) {", ncp);
    line(x, "  uint pos = kp[1].x + pid * %du + k;", ncp);
    line(x, "  uint v = kp[1].w == 0u ? pos : kp[1].z != 0u ? ib[pos] : ((ib[pos >> 1] >> ((pos & 1u) * 16u)) & 0xFFFFu);");
    line(x, "  cpi[k] = v - kp[1].y;");
    line(x, "}");
    line(x, "cpo += pid * %du * ocs; pco += pid * pcs;", ocp);
    line(x, "float vPrim = as_type<float>(pid);");
    // control point phase (pass-through when absent)
    line(x, "for (uint j = 0u; j < %du; j++) {", ocp);
    x->ind++;
    line(x, "float vOutCP = as_type<float>(j);");
    if (cp_from >= 0) {
        x->phase = 1;
        for (int r = 0; r < 32; r++) if (info->cp_out_regs >> r & 1) line(x, "float4 o%d = 0.0f;", r);
        locals(x);
        x->base_ind = x->ind;
        body_range(x, cp_from, cp_to);
        for (int r = 0; r < 32; r++) if (info->cp_out_regs >> r & 1) line(x, "if (%du < ocs) cpo[j * ocs + %du] = o%d;", r, r, r);
    } else {
        line(x, "for (uint r = 0u; r < ocs; r++) cpo[j * ocs + r] = r < ins ? vsout[cpi[j] * ins + r] : float4(0.0f);");
    }
    line(x, "(void)vOutCP;");
    x->ind--;
    line(x, "}");
    // fork / join phases share the patch constant registers
    line(x, "float4 opc[32];");
    line(x, "for (int r = 0; r < 32; r++) opc[r] = float4(0.0f);");
    for (int k = 0; k < nph && !x->failed; k++) {
        x->phase = 3;
        line(x, "{");
        x->ind++;
        line(x, "float vInst = 0.0f; (void)vInst;");
        locals(x);
        x->base_ind = x->ind;
        body_range(x, ph_from[k], ph_to[k]);
        x->ind--;
        line(x, "}");
    }
    line(x, "for (uint r = 0u; r < pcs && r < 32u; r++) pco[r] = opc[r];");
    line(x, "tf[pid] = half4(half(opc[%d].%c), half(opc[%d].%c), half(opc[%d].%c), half(opc[%d].%c));",
         x->tf_reg[0], XYZW[x->tf_comp[0]], x->tf_reg[1], XYZW[x->tf_comp[1]], x->tf_reg[2], XYZW[x->tf_comp[2]], x->tf_reg[3], XYZW[x->tf_comp[3]]);
    line(x, "(void)vPrim;");
    sput(o, "}\n");
}

static void gen_ds(Ctx *x) {
    DxInfo *info = x->info;
    Str *o = &x->s;
    if (info->tess_domain != 2) { fail(x, "domain shader domain %d (only triangles supported)", info->tess_domain); return; }
    int ncp = info->in_cp ? info->in_cp : 3;
    sput(o, "struct VOut {\n  float4 pos [[position]];\n");
    for (int r = 0; r < 32; r++) if (r != info->pos_reg && ((info->out_regs | x->extra_out) >> r & 1))
        sput(o, "  float4 r%d [[user(r%d)]];\n", r, r);
    if (x->nclip) sput(o, "  float clip [[clip_distance]] [%d];\n", x->nclip);
    sput(o, "};\n");
    emit_icb(x);
    sput(o, "\n[[patch(triangle)]] vertex VOut main0(");
    Str p = { 0 };
    sput(&p, "uint pid [[patch_id]], float3 bary [[position_in_patch]]");
    resources_params(x, &p);
    sput(&p, ",\n  constant uint4 *kp [[buffer(14)]],\n  device const float4 *cpb [[buffer(16)]],\n  device const float4 *pcb [[buffer(17)]]");
    sput(o, "%s) {\n", p.buf);
    free(p.buf);
    line(x, "uint cps = kp[0].z, pcs = kp[0].w;");
    line(x, "device const float4 *cpin = cpb + pid * %du * cps;", ncp);
    line(x, "device const float4 *pcin = pcb + pid * pcs;");
    line(x, "float4 vDomain = float4(bary, 0.0f);");
    line(x, "float vPrim = as_type<float>(pid); (void)vPrim; (void)pcin; (void)cpin;");
    for (int r = 0; r < 32; r++) if (x->out_decl >> r & 1) line(x, "float4 o%d = 0.0f;", r);
    if (info->pos_reg >= 0 && !(x->out_decl >> info->pos_reg & 1)) line(x, "float4 o%d = 0.0f;", info->pos_reg);
    locals(x);
    body(x);
    sput(o, "}\n");
}

static void ctx_free(Ctx *x) {
    free(x->ins); free(x->pool); free(x->icb);
}

char *dx_translate(const void *dxbc, size_t len, DxInfo *info, uint32_t extra_out_regs, char *err, size_t errlen) {
    return dx_translate_mode(dxbc, len, info, extra_out_regs, DX_MODE_NORMAL, err, errlen);
}
char *dx_translate_mode(const void *dxbc, size_t len, DxInfo *info, uint32_t extra_out_regs, int mode, char *err, size_t errlen) {
    Ctx x; memset(&x, 0, sizeof x);
    x.err = err; x.errlen = errlen; x.info = info; x.mode = mode;
    memset(x.tf_reg, -1, sizeof x.tf_reg);
    if (err && errlen) err[0] = 0;
    if (!prepare(&x, dxbc, len)) { ctx_free(&x); return NULL; }
    x.extra_out = extra_out_regs & ~info->out_regs;
    sput(&x.s, "%s\n", PRELUDE);
    switch (info->stage) {
    case DX_VS: if (mode == DX_MODE_VS_KERNEL) gen_vs_kernel(&x); else gen_vs(&x); break;
    case DX_PS: gen_ps(&x); break;
    case DX_HS: gen_hs(&x); break;
    case DX_DS: gen_ds(&x); break;
    default: fail(&x, "shader stage %d not supported yet", info->stage);
    }
    ctx_free(&x);
    if (x.failed) { free(x.s.buf); return NULL; }
    return x.s.buf;
}

int dx_reflect(const void *dxbc, size_t len, DxInfo *info, char *err, size_t errlen) {
    Ctx x; memset(&x, 0, sizeof x);
    x.err = err; x.errlen = errlen; x.info = info;
    memset(x.tf_reg, -1, sizeof x.tf_reg);
    int ok = prepare(&x, dxbc, len);
    ctx_free(&x);
    return ok;
}
