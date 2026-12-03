// D3D10/11 shader bytecode (DXBC container, SM4.x/SM5.0) -> Metal Shading Language.
#pragma once
#include <stddef.h>
#include <stdint.h>

enum { DX_PS = 0, DX_VS = 1, DX_GS = 2, DX_HS = 3, DX_DS = 4, DX_CS = 5 };
// D3D_NAME system values (signature sv field)
enum { DXSV_UNDEFINED = 0, DXSV_POSITION = 1, DXSV_CLIP = 2, DXSV_CULL = 3, DXSV_RTINDEX = 4, DXSV_VPINDEX = 5,
       DXSV_VERTEXID = 6, DXSV_PRIMID = 7, DXSV_INSTANCEID = 8, DXSV_FRONTFACE = 9, DXSV_SAMPLEINDEX = 10,
       DXSV_TARGET = 64, DXSV_DEPTH = 65, DXSV_COVERAGE = 66 };
// resource dimensions (D3D10_SB_RESOURCE_DIMENSION)
enum { DXR_UNKNOWN = 0, DXR_BUFFER, DXR_TEX1D, DXR_TEX2D, DXR_TEX2DMS, DXR_TEX3D, DXR_TEXCUBE, DXR_TEX1DARR,
       DXR_TEX2DARR, DXR_TEX2DMSARR, DXR_TEXCUBEARR };

typedef struct {
    char name[32];
    uint8_t index, reg, mask, sv, comp;   // comp: 1 uint, 2 sint, 3 float
} DxSigElem;

#define DX_MAX_SRV 128
typedef struct {
    int stage, major, minor;
    DxSigElem in[32], out[32];
    int n_in, n_out;
    uint32_t in_regs;            // input registers declared (vs: attributes; ps: interpolants incl. position)
    uint32_t out_regs;           // output registers written (vs: interpolants incl. position; ps: render targets)
    int pos_reg;                 // vs: SV_Position output register, ps: SV_Position input register (-1 none)
    uint8_t tex_dim[DX_MAX_SRV]; // DXR_* per t# (0 = unused)
    uint8_t tex_ret[DX_MAX_SRV]; // 0 float, 1 sint, 2 uint
    uint32_t samplers;           // s# used
    uint16_t cbs;                // cb# used
    uint16_t cb_size[14];        // float4 count per cb#
    int writes_depth;
    // tessellation (hs/ds)
    int in_cp, out_cp, tess_domain, tess_partition, tess_prim;
    float max_tess;
    uint32_t cp_out_regs, pc_out_regs;   // hs: control-point outputs / patch-constant outputs (o#)
    uint32_t pc_in_regs;                 // ds: patch constants read
} DxInfo;

// Translate a DXBC blob. `extra_out_regs` (VS only): interpolant registers the paired PS reads that this
// VS does not write; they are emitted as zero so the stages link. Returns a malloc'd MSL string whose
// entry point is `main0`, or NULL with a message in `err`.
char *dx_translate(const void *dxbc, size_t len, DxInfo *info, uint32_t extra_out_regs, char *err, size_t errlen);
// Tessellation support (see the tessellation section of dxbc2msl.c for the buffer layout):
//   DX_MODE_VS_KERNEL: a vertex shader as a compute kernel writing its outputs to a buffer (feeds the hull shader).
// Hull shaders always translate to a kernel, domain shaders to a Metal post-tessellation vertex function.
enum { DX_MODE_NORMAL = 0, DX_MODE_VS_KERNEL = 1 };
char *dx_translate_mode(const void *dxbc, size_t len, DxInfo *info, uint32_t extra_out_regs, int mode, char *err, size_t errlen);
// Reflection only.
int dx_reflect(const void *dxbc, size_t len, DxInfo *info, char *err, size_t errlen);
