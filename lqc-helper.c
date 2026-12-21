/*
 * lqc-helper.exe  -  measurement helper for Laptop Quality Checker
 * All output is JSON (one object per line) on stdout.
 *
 * Commands:
 *   cpuinfo                         core topology (P/E cores, SMT)
 *   cpu <threads|0> <seconds> <interval_ms>   CPU load + throughput samples
 *   membw <seconds>                 multi-threaded RAM read bandwidth (GB/s)
 *   gpulist                         DXGI adapters (vendor, device id, VRAM)
 *   gpu <seconds> [adapter|auto]    D3D11 compute stress with result checking
 *   vram <MB> [adapter|auto]        VRAM write/verify pattern test
 *   nvme <physicalDriveNumber>      NVMe SMART / health log
 *   disk <directory> <MB>           sequential + 4K random speed test
 *   displays                        display adapters, monitors, modes, panel preferred mode
 * Build: x86_64-w64-mingw32-gcc -O2 -static lqc-helper.c -o lqc-helper.exe -ld3d11 -ldxgi -luuid -lsetupapi -lpdh -lshell32
 *   gpumon <seconds> <luid|auto> [interval_ms]   GPU load / temperature / clock from Windows itself
 *                                   (works for NVIDIA, AMD and Intel; what Task Manager shows)
 */
#define WIN32_LEAN_AND_MEAN
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00
#endif
#define COBJMACROS
#define INITGUID
#include <windows.h>
#include <winioctl.h>
#include <shellapi.h>
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <math.h>
#include <d3d11.h>
#include <dxgi.h>
#include <d3dcommon.h>

/* ------------------------------------------------------------------ util */
static double now_s(void) {
    static LARGE_INTEGER f = {0};
    LARGE_INTEGER c;
    if (!f.QuadPart) QueryPerformanceFrequency(&f);
    QueryPerformanceCounter(&c);
    return (double)c.QuadPart / (double)f.QuadPart;
}

static void json_str(const char *s) {
    putchar('"');
    for (; s && *s; s++) {
        unsigned char ch = (unsigned char)*s;
        if (ch == '"' || ch == '\\') { putchar('\\'); putchar(ch); }
        else if (ch < 0x20) printf("\\u%04x", ch);
        else putchar(ch);
    }
    putchar('"');
}

static void json_wstr(const WCHAR *w) {
    char buf[1024];
    buf[0] = 0;
    if (w) WideCharToMultiByte(CP_UTF8, 0, w, -1, buf, sizeof(buf), NULL, NULL);
    buf[sizeof(buf) - 1] = 0;
    json_str(buf);
}

static int nlogical(void) {
    DWORD n = GetActiveProcessorCount(ALL_PROCESSOR_GROUPS);
    return n ? (int)n : 1;
}

/* --------------------------------------------------------------- cpuinfo */
static int cmd_cpuinfo(void) {
    DWORD len = 0;
    GetLogicalProcessorInformationEx(RelationProcessorCore, NULL, &len);
    BYTE *buf = (BYTE *)malloc(len ? len : 1);
    if (!buf || !GetLogicalProcessorInformationEx(RelationProcessorCore,
            (PSYSTEM_LOGICAL_PROCESSOR_INFORMATION_EX)buf, &len)) {
        printf("{\"error\":\"GetLogicalProcessorInformationEx failed\"}\n");
        return 1;
    }
    int cores = 0, maxEff = 0, minEff = 255;
    int effCount[256] = {0}, effSmt[256] = {0};
    static int lpEff[512], lpCore[512];
    for (int i = 0; i < 512; i++) { lpEff[i] = -1; lpCore[i] = -1; }
    for (DWORD off = 0; off < len;) {
        PSYSTEM_LOGICAL_PROCESSOR_INFORMATION_EX p = (PSYSTEM_LOGICAL_PROCESSOR_INFORMATION_EX)(buf + off);
        if (p->Relationship == RelationProcessorCore) {
            int e = ((const BYTE *)&p->Processor)[1]; /* EfficiencyClass follows Flags */
            cores++;
            effCount[e]++;
            if (p->Processor.Flags & LTP_PC_SMT) effSmt[e]++;
            if (e > maxEff) maxEff = e;
            if (e < minEff) minEff = e;
            for (int g = 0; g < p->Processor.GroupCount; g++) {
                KAFFINITY m = p->Processor.GroupMask[g].Mask;
                int gr = p->Processor.GroupMask[g].Group;
                for (int b = 0; b < 64; b++) if (m & ((KAFFINITY)1 << b)) { int lp = gr * 64 + b; if (lp < 512) { lpEff[lp] = e; lpCore[lp] = cores - 1; } }
            }
        }
        off += p->Size;
    }
    int pCores = effCount[maxEff];
    int eCores = cores - pCores;
    int smtCores = 0;
    for (int i = 0; i < 256; i++) smtCores += effSmt[i];
    int pSmt = effSmt[maxEff], eSmt = smtCores - pSmt;
    printf("{\"cores\":%d,\"logical\":%d,\"pCores\":%d,\"eCores\":%d,\"smtCores\":%d,\"pSmt\":%d,\"eSmt\":%d,\"classes\":%d,\"hybrid\":%s,\"lp\":[",
           cores, nlogical(), pCores, eCores, smtCores, pSmt, eSmt, maxEff - minEff + 1, (maxEff != minEff) ? "true" : "false");
    /* one entry per logical processor: "group,index" as Windows performance counters name it, its core and P/E */
    int first = 1;
    for (int i = 0; i < 512; i++) if (lpEff[i] >= 0) {
        printf("%s{\"id\":\"%d,%d\",\"core\":%d,\"p\":%d}", first ? "" : ",", i / 64, i % 64, lpCore[i], (maxEff == minEff || lpEff[i] == maxEff) ? 1 : 0);
        first = 0;
    }
    printf("]}\n");
    free(buf);
    return 0;
}

/* ------------------------------------------------------------------- cpu */
typedef struct {
    volatile LONG64 ops;
    int idx;
    uint64_t sink;
    char pad[40];
} cpu_worker_t;

static volatile LONG g_stop = 0;

static DWORD WINAPI cpu_worker(LPVOID arg) {
    cpu_worker_t *w = (cpu_worker_t *)arg;
    uint64_t x = 0x9E3779B97F4A7C15ULL ^ (uint64_t)(w->idx + 1);
    uint64_t y = 0xD1B54A32D192ED03ULL;
    double a = 1.0, b = 0.5, c = 0.25, d = 0.125;
    const double m = 0.99999, k = 1e-6;
    uint32_t table[256];
    for (int i = 0; i < 256; i++) table[i] = (uint32_t)(i * 2654435761u);
    while (!g_stop) {
        for (int i = 0; i < 2048; i++) {
            x ^= x << 13; x ^= x >> 7; x ^= x << 17;
            y = y * 6364136223846793005ULL + 1442695040888963407ULL;
            uint32_t t = table[(x ^ y) & 255];
            table[(y >> 8) & 255] ^= t + (uint32_t)i;
            a = a * m + k * (double)(t & 15);
            b = b * m + k * (double)((x >> 3) & 15);
            c = c * m + k * a;
            d = d * m + k * b;
            a = a + sqrt(c + 1.0) * 1e-9;
        }
        w->ops++;
    }
    w->sink = x ^ y ^ (uint64_t)((a + b + c + d) * 1000.0) ^ table[17];
    return 0;
}

/* Group affinity of one core of the highest efficiency class (a performance core). */
static int perf_core_affinity(GROUP_AFFINITY *ga) {
    DWORD len = 0;
    GetLogicalProcessorInformationEx(RelationProcessorCore, NULL, &len);
    BYTE *buf = (BYTE *)malloc(len ? len : 1);
    int found = 0, best = -1;
    if (buf && GetLogicalProcessorInformationEx(RelationProcessorCore, (PSYSTEM_LOGICAL_PROCESSOR_INFORMATION_EX)buf, &len)) {
        for (DWORD off = 0; off < len;) {
            PSYSTEM_LOGICAL_PROCESSOR_INFORMATION_EX p = (PSYSTEM_LOGICAL_PROCESSOR_INFORMATION_EX)(buf + off);
            if (p->Relationship == RelationProcessorCore) {
                int e = ((const BYTE *)&p->Processor)[1];
                if (e > best) { best = e; memset(ga, 0, sizeof *ga); ga->Group = p->Processor.GroupMask[0].Group; ga->Mask = p->Processor.GroupMask[0].Mask; found = 1; }
            }
            off += p->Size;
        }
    }
    free(buf);
    return found;
}

static int cmd_cpu(int threads, double seconds, int interval_ms) {
    if (threads <= 0) threads = nlogical();
    if (interval_ms < 100) interval_ms = 1000;
    cpu_worker_t *w = (cpu_worker_t *)_aligned_malloc(sizeof(cpu_worker_t) * threads, 64);
    HANDLE *h = (HANDLE *)calloc(threads, sizeof(HANDLE));
    memset(w, 0, sizeof(cpu_worker_t) * threads);
    g_stop = 0;
    for (int i = 0; i < threads; i++) {
        w[i].idx = i;
        h[i] = CreateThread(NULL, 0, cpu_worker, &w[i], CREATE_SUSPENDED, NULL);
        GROUP_AFFINITY ga;
        if (threads == 1 && perf_core_affinity(&ga)) SetThreadGroupAffinity(h[i], &ga, NULL);
        ResumeThread(h[i]);
    }
    double t0 = now_s(), tl = t0;
    LONG64 last = 0, total = 0;
    double first = -1, lastRate = 0, minRate = 1e300, maxRate = 0, sum = 0;
    int samples = 0;
    while (now_s() - t0 < seconds) {
        Sleep(interval_ms);
        double t = now_s();
        total = 0;
        for (int i = 0; i < threads; i++) total += w[i].ops;
        double rate = (double)(total - last) / (t - tl);
        last = total; tl = t;
        if (first < 0) first = rate;
        lastRate = rate;
        if (rate < minRate) minRate = rate;
        if (rate > maxRate) maxRate = rate;
        sum += rate; samples++;
        printf("{\"t\":%.1f,\"rate\":%.1f}\n", t - t0, rate);
        fflush(stdout);
    }
    g_stop = 1;
    WaitForMultipleObjects(threads > 64 ? 64 : threads, h, TRUE, 5000);
    uint64_t sink = 0;
    for (int i = 0; i < threads; i++) { sink ^= w[i].sink; CloseHandle(h[i]); }
    double el = now_s() - t0;
    printf("{\"done\":true,\"threads\":%d,\"seconds\":%.1f,\"avg\":%.1f,\"first\":%.1f,\"last\":%.1f,\"min\":%.1f,\"max\":%.1f,\"sink\":%u}\n",
           threads, el, samples ? sum / samples : 0, first, lastRate, samples ? minRate : 0, maxRate, (unsigned)(sink & 0xff));
    fflush(stdout);
    return 0;
}

/* ----------------------------------------------------------------- membw */
typedef struct {
    const uint64_t *base;
    size_t n;
    volatile LONG64 bytes;
    uint64_t sink;
} mem_worker_t;

static DWORD WINAPI mem_worker(LPVOID arg) {
    mem_worker_t *w = (mem_worker_t *)arg;
    uint64_t s0 = 0, s1 = 0, s2 = 0, s3 = 0;
    while (!g_stop) {
        const uint64_t *p = w->base;
        for (size_t i = 0; i < w->n; i += 8) {
            s0 += p[i] ^ p[i + 4];
            s1 += p[i + 1] ^ p[i + 5];
            s2 += p[i + 2] ^ p[i + 6];
            s3 += p[i + 3] ^ p[i + 7];
        }
        w->bytes += (LONG64)(w->n * 8);
    }
    w->sink = s0 + s1 + s2 + s3;
    return 0;
}

static int cmd_membw(double seconds, int mb) {
    int threads = nlogical();
    if (mb < 256) mb = 1024;
    size_t total = (size_t)mb * 1024 * 1024; /* working set far beyond any cache */
    uint64_t *buf = (uint64_t *)VirtualAlloc(NULL, total, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
    if (!buf) {
        total /= 2;
        buf = (uint64_t *)VirtualAlloc(NULL, total, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
    }
    if (!buf) { printf("{\"error\":\"alloc failed\"}\n"); return 1; }
    size_t words = total / 8;
    for (size_t i = 0; i < words; i++) buf[i] = i * 0x9E3779B97F4A7C15ULL;
    size_t per = (words / threads) & ~(size_t)7;
    mem_worker_t *w = (mem_worker_t *)calloc(threads, sizeof(mem_worker_t));
    HANDLE *h = (HANDLE *)calloc(threads, sizeof(HANDLE));
    g_stop = 0;
    for (int i = 0; i < threads; i++) {
        w[i].base = buf + per * i;
        w[i].n = per;
        h[i] = CreateThread(NULL, 0, mem_worker, &w[i], 0, NULL);
    }
    Sleep(500); /* warm-up */
    LONG64 b0 = 0;
    for (int i = 0; i < threads; i++) b0 += w[i].bytes;
    double t0 = now_s();
    Sleep((DWORD)(seconds * 1000));
    LONG64 b1 = 0;
    for (int i = 0; i < threads; i++) b1 += w[i].bytes;
    double t1 = now_s();
    g_stop = 1;
    WaitForMultipleObjects(threads > 64 ? 64 : threads, h, TRUE, 10000);
    uint64_t sink = 0;
    for (int i = 0; i < threads; i++) { sink ^= w[i].sink; CloseHandle(h[i]); }
    VirtualFree(buf, 0, MEM_RELEASE);
    printf("{\"readGBs\":%.2f,\"threads\":%d,\"workingSetMB\":%u,\"sink\":%u}\n",
           (double)(b1 - b0) / (t1 - t0) / 1e9, threads, (unsigned)(total >> 20), (unsigned)(sink & 0xff));
    return 0;
}

/* ------------------------------------------------------------------- GPU */
typedef HRESULT(WINAPI *PFN_D3DCompile)(LPCVOID, SIZE_T, LPCSTR, const D3D_SHADER_MACRO *,
                                        ID3DInclude *, LPCSTR, LPCSTR, UINT, UINT, ID3DBlob **, ID3DBlob **);

static IDXGIAdapter1 *pick_adapter(const char *sel, DXGI_ADAPTER_DESC1 *outDesc, int *outIndex) {
    IDXGIFactory1 *f = NULL;
    if (FAILED(CreateDXGIFactory1(&IID_IDXGIFactory1, (void **)&f))) return NULL;
    IDXGIAdapter1 *best = NULL;
    DXGI_ADAPTER_DESC1 bestDesc;
    int bestScore = -1, bestIdx = -1;
    int want = (sel && strcmp(sel, "auto") != 0) ? atoi(sel) : -1;
    IDXGIAdapter1 *a = NULL;
    for (UINT i = 0; IDXGIFactory1_EnumAdapters1(f, i, &a) != DXGI_ERROR_NOT_FOUND; i++) {
        DXGI_ADAPTER_DESC1 d;
        IDXGIAdapter1_GetDesc1(a, &d);
        int score;
        if (want >= 0) score = ((int)i == want) ? 1000 : -2;
        else if (d.Flags & DXGI_ADAPTER_FLAG_SOFTWARE || d.VendorId == 0x1414) score = -2;
        else {
            score = (int)(d.DedicatedVideoMemory >> 26); /* 64 MB units */
            if (d.VendorId == 0x10DE) score += 100000;      /* NVIDIA first */
            else if (d.VendorId == 0x1002 && d.DedicatedVideoMemory > ((SIZE_T)2 << 30)) score += 50000;
        }
        if (score > bestScore) {
            if (best) IDXGIAdapter1_Release(best);
            best = a; bestDesc = d; bestScore = score; bestIdx = (int)i;
        } else {
            IDXGIAdapter1_Release(a);
        }
    }
    IDXGIFactory1_Release(f);
    if (best && bestScore >= 0) {
        if (outDesc) *outDesc = bestDesc;
        if (outIndex) *outIndex = bestIdx;
        return best;
    }
    if (best) IDXGIAdapter1_Release(best);
    return NULL;
}

static int cmd_gpulist(void) {
    IDXGIFactory1 *f = NULL;
    if (FAILED(CreateDXGIFactory1(&IID_IDXGIFactory1, (void **)&f))) {
        printf("{\"error\":\"CreateDXGIFactory1 failed\"}\n");
        return 1;
    }
    IDXGIAdapter1 *a = NULL;
    printf("{\"adapters\":[");
    for (UINT i = 0; IDXGIFactory1_EnumAdapters1(f, i, &a) != DXGI_ERROR_NOT_FOUND; i++) {
        DXGI_ADAPTER_DESC1 d;
        IDXGIAdapter1_GetDesc1(a, &d);
        printf("%s{\"index\":%u,\"name\":", i ? "," : "", i);
        json_wstr(d.Description);
        printf(",\"vendorId\":\"%04X\",\"deviceId\":\"%04X\",\"subSysId\":\"%08X\",\"revision\":%u,"
               "\"dedicatedMB\":%llu,\"sharedMB\":%llu,\"luid\":\"%08lX_%08lX\",\"software\":%s}",
               d.VendorId, d.DeviceId, d.SubSysId, d.Revision,
               (unsigned long long)(d.DedicatedVideoMemory >> 20), (unsigned long long)(d.SharedSystemMemory >> 20),
               (unsigned long)d.AdapterLuid.HighPart, (unsigned long)d.AdapterLuid.LowPart,
               (d.Flags & DXGI_ADAPTER_FLAG_SOFTWARE) ? "true" : "false");
        IDXGIAdapter1_Release(a);
    }
    printf("]}\n");
    IDXGIFactory1_Release(f);
    return 0;
}

static const char *g_stress_hlsl =
    "RWStructuredBuffer<uint> outH : register(u0);\n"
    "RWStructuredBuffer<float> outF : register(u1);\n"
    "cbuffer P : register(b0) { uint iters; uint seed; float m; float c; };\n"
    "[numthreads(256,1,1)]\n"
    "void main(uint3 id : SV_DispatchThreadID) {\n"
    "  uint h = (id.x * 2654435761u) ^ seed;\n"
    "  float f = (float)(id.x & 1023) * 0.0009765625f;\n"
    "  float a0=f, a1=f+0.1f, a2=f+0.2f, a3=f+0.3f, a4=f+0.4f, a5=f+0.5f, a6=f+0.6f, a7=f+0.7f;\n"
    "  [loop] for (uint i = 0; i < iters; i++) {\n"
    "    [unroll] for (int k = 0; k < 16; k++) {\n"
    "      a0=mad(a0,m,c); a1=mad(a1,m,c); a2=mad(a2,m,c); a3=mad(a3,m,c);\n"
    "      a4=mad(a4,m,c); a5=mad(a5,m,c); a6=mad(a6,m,c); a7=mad(a7,m,c);\n"
    "    }\n"
    "    h ^= h << 13; h ^= h >> 17; h ^= h << 5; h += i;\n"
    "  }\n"
    "  outH[id.x] = h;\n"
    "  outF[id.x] = a0+a1+a2+a3+a4+a5+a6+a7;\n"
    "}\n";

static uint32_t expected_hash(uint32_t idx, uint32_t seed, uint32_t iters) {
    uint32_t h = (idx * 2654435761u) ^ seed;
    for (uint32_t i = 0; i < iters; i++) {
        h ^= h << 13; h ^= h >> 17; h ^= h << 5; h += i;
    }
    return h;
}

typedef struct { uint32_t iters, seed; float m, c; } stress_cb_t;

static ID3D11ComputeShader *compile_cs(ID3D11Device *dev, const char *src, const char **err) {
    HMODULE hc = LoadLibraryA("d3dcompiler_47.dll");
    if (!hc) { *err = "d3dcompiler_47.dll not found"; return NULL; }
    PFN_D3DCompile comp = (PFN_D3DCompile)(void *)GetProcAddress(hc, "D3DCompile");
    if (!comp) { *err = "D3DCompile missing"; return NULL; }
    ID3DBlob *blob = NULL, *eb = NULL;
    HRESULT hr = comp(src, strlen(src), "lqc", NULL, NULL, "main", "cs_5_0", (1 << 15) /*OPT3*/, 0, &blob, &eb);
    if (FAILED(hr)) {
        static char msg[512];
        snprintf(msg, sizeof msg, "shader compile failed: %s", eb ? (const char *)ID3D10Blob_GetBufferPointer(eb) : "?");
        *err = msg;
        return NULL;
    }
    ID3D11ComputeShader *cs = NULL;
    hr = ID3D11Device_CreateComputeShader(dev, ID3D10Blob_GetBufferPointer(blob), ID3D10Blob_GetBufferSize(blob), NULL, &cs);
    ID3D10Blob_Release(blob);
    if (FAILED(hr)) { *err = "CreateComputeShader failed"; return NULL; }
    return cs;
}

static int make_device(const char *sel, ID3D11Device **dev, ID3D11DeviceContext **ctx, DXGI_ADAPTER_DESC1 *desc, int *idx) {
    IDXGIAdapter1 *ad = pick_adapter(sel, desc, idx);
    if (!ad) { printf("{\"error\":\"no suitable GPU adapter\"}\n"); return 0; }
    D3D_FEATURE_LEVEL fl, levels[] = {D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0};
    HRESULT hr = D3D11CreateDevice((IDXGIAdapter *)ad, D3D_DRIVER_TYPE_UNKNOWN, NULL, 0, levels, 2,
                                   D3D11_SDK_VERSION, dev, &fl, ctx);
    if (FAILED(hr))
        hr = D3D11CreateDevice((IDXGIAdapter *)ad, D3D_DRIVER_TYPE_UNKNOWN, NULL, 0, levels + 1, 1,
                               D3D11_SDK_VERSION, dev, &fl, ctx);
    IDXGIAdapter1_Release(ad);
    if (FAILED(hr)) { printf("{\"error\":\"D3D11CreateDevice failed\",\"hr\":\"%08lX\"}\n", (unsigned long)hr); return 0; }
    return 1;
}

static ID3D11Buffer *make_uav_buffer(ID3D11Device *dev, UINT bytes, UINT stride, int raw, ID3D11UnorderedAccessView **uav) {
    D3D11_BUFFER_DESC bd;
    memset(&bd, 0, sizeof bd);
    bd.ByteWidth = bytes;
    bd.Usage = D3D11_USAGE_DEFAULT;
    bd.BindFlags = D3D11_BIND_UNORDERED_ACCESS;
    if (raw) bd.MiscFlags = D3D11_RESOURCE_MISC_BUFFER_ALLOW_RAW_VIEWS;
    else { bd.MiscFlags = D3D11_RESOURCE_MISC_BUFFER_STRUCTURED; bd.StructureByteStride = stride; }
    ID3D11Buffer *b = NULL;
    if (FAILED(ID3D11Device_CreateBuffer(dev, &bd, NULL, &b))) return NULL;
    D3D11_UNORDERED_ACCESS_VIEW_DESC ud;
    memset(&ud, 0, sizeof ud);
    ud.ViewDimension = D3D11_UAV_DIMENSION_BUFFER;
    if (raw) {
        ud.Format = DXGI_FORMAT_R32_TYPELESS;
        ud.Buffer.Flags = D3D11_BUFFER_UAV_FLAG_RAW;
        ud.Buffer.NumElements = bytes / 4;
    } else {
        ud.Format = DXGI_FORMAT_UNKNOWN;
        ud.Buffer.NumElements = bytes / stride;
    }
    if (FAILED(ID3D11Device_CreateUnorderedAccessView(dev, (ID3D11Resource *)b, &ud, uav))) {
        ID3D11Buffer_Release(b);
        return NULL;
    }
    return b;
}

static ID3D11Buffer *make_staging(ID3D11Device *dev, UINT bytes) {
    D3D11_BUFFER_DESC bd;
    memset(&bd, 0, sizeof bd);
    bd.ByteWidth = bytes;
    bd.Usage = D3D11_USAGE_STAGING;
    bd.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    ID3D11Buffer *b = NULL;
    ID3D11Device_CreateBuffer(dev, &bd, NULL, &b);
    return b;
}

static ID3D11Buffer *make_cb(ID3D11Device *dev, UINT bytes) {
    D3D11_BUFFER_DESC bd;
    memset(&bd, 0, sizeof bd);
    bd.ByteWidth = (bytes + 15) & ~15u;
    bd.Usage = D3D11_USAGE_DYNAMIC;
    bd.BindFlags = D3D11_BIND_CONSTANT_BUFFER;
    bd.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
    ID3D11Buffer *b = NULL;
    ID3D11Device_CreateBuffer(dev, &bd, NULL, &b);
    return b;
}

static void update_cb(ID3D11DeviceContext *ctx, ID3D11Buffer *cb, const void *data, size_t n) {
    D3D11_MAPPED_SUBRESOURCE ms;
    if (SUCCEEDED(ID3D11DeviceContext_Map(ctx, (ID3D11Resource *)cb, 0, D3D11_MAP_WRITE_DISCARD, 0, &ms))) {
        memcpy(ms.pData, data, n);
        ID3D11DeviceContext_Unmap(ctx, (ID3D11Resource *)cb, 0);
    }
}

/* wait for a query; returns 0 ok, else HRESULT failure */
static HRESULT wait_query(ID3D11Device *dev, ID3D11DeviceContext *ctx, ID3D11Query *q, double timeout_s) {
    double t0 = now_s();
    BOOL done = FALSE;
    for (;;) {
        HRESULT hr = ID3D11DeviceContext_GetData(ctx, (ID3D11Asynchronous *)q, &done, sizeof done, 0);
        if (hr == S_OK && done) return S_OK;
        if (FAILED(hr)) return hr;
        HRESULT rr = ID3D11Device_GetDeviceRemovedReason(dev);
        if (rr != S_OK) return rr;
        if (now_s() - t0 > timeout_s) return HRESULT_FROM_WIN32(WAIT_TIMEOUT);
        Sleep(1);
    }
}

static void print_adapter(const DXGI_ADAPTER_DESC1 *d, int idx) {
    printf("{\"adapter\":");
    json_wstr(d->Description);
    printf(",\"index\":%d,\"vendorId\":\"%04X\",\"deviceId\":\"%04X\",\"dedicatedMB\":%llu}\n", idx, d->VendorId,
           d->DeviceId, (unsigned long long)(d->DedicatedVideoMemory >> 20));
    fflush(stdout);
}

static int cmd_gpu(double seconds, const char *sel) {
    ID3D11Device *dev = NULL;
    ID3D11DeviceContext *ctx = NULL;
    DXGI_ADAPTER_DESC1 desc;
    int idx = -1;
    if (!make_device(sel, &dev, &ctx, &desc, &idx)) return 2;
    print_adapter(&desc, idx);
    const char *err = NULL;
    ID3D11ComputeShader *cs = compile_cs(dev, g_stress_hlsl, &err);
    if (!cs) { printf("{\"error\":"); json_str(err); printf("}\n"); return 2; }

    const UINT groups = 4096, threads = groups * 256; /* 1M threads */
    ID3D11UnorderedAccessView *uavH = NULL, *uavF = NULL;
    ID3D11Buffer *bH = make_uav_buffer(dev, threads * 4, 4, 0, &uavH);
    ID3D11Buffer *bF = make_uav_buffer(dev, threads * 4, 4, 0, &uavF);
    ID3D11Buffer *stg = make_staging(dev, threads * 4);
    ID3D11Buffer *cb = make_cb(dev, sizeof(stress_cb_t));
    if (!bH || !bF || !stg || !cb) { printf("{\"error\":\"buffer creation failed\"}\n"); return 2; }
    ID3D11Query *q[3];
    D3D11_QUERY_DESC qd = {D3D11_QUERY_EVENT, 0};
    for (int i = 0; i < 3; i++) ID3D11Device_CreateQuery(dev, &qd, &q[i]);

    ID3D11DeviceContext_CSSetShader(ctx, cs, NULL, 0);
    ID3D11UnorderedAccessView *uavs[2] = {uavH, uavF};
    ID3D11DeviceContext_CSSetUnorderedAccessViews(ctx, 0, 2, uavs, NULL);
    ID3D11DeviceContext_CSSetConstantBuffers(ctx, 0, 1, &cb);

    stress_cb_t p = {32, 0x1234567u, 0.99999f, 1e-5f};
    /* calibrate: aim for ~25 ms per dispatch (well under the 2 s driver watchdog) */
    for (int it = 0; it < 12; it++) {
        update_cb(ctx, cb, &p, sizeof p);
        double t0 = now_s();
        ID3D11DeviceContext_Dispatch(ctx, groups, 1, 1);
        ID3D11DeviceContext_End(ctx, (ID3D11Asynchronous *)q[0]);
        HRESULT hr = wait_query(dev, ctx, q[0], 10.0);
        if (FAILED(hr)) { printf("{\"event\":\"device_error\",\"phase\":\"calibrate\",\"hr\":\"%08lX\"}\n", (unsigned long)hr); return 3; }
        double dt = now_s() - t0;
        if (dt < 0.004) p.iters *= 4;
        else {
            double scale = 0.025 / dt;
            if (scale > 4) scale = 4;
            if (scale < 0.25) scale = 0.25;
            uint32_t ni = (uint32_t)(p.iters * scale);
            if (ni < 4) ni = 4;
            if (ni > 200000) ni = 200000;
            if (it > 4 && fabs(scale - 1.0) < 0.15) break;
            p.iters = ni;
        }
    }
    update_cb(ctx, cb, &p, sizeof p);
    printf("{\"calibrated_iters\":%u,\"threads\":%u}\n", p.iters, threads);
    fflush(stdout);

    const double flopPerDispatch = (double)threads * p.iters * 128.0 * 2.0;
    double t0 = now_s(), tl = t0, tCheck = t0;
    long long disp = 0, dispLast = 0, checks = 0, mismatches = 0;
    double peak = 0, sumG = 0;
    int samples = 0, qi = 0, inflight = 0;
    int exitCode = 0;
    uint32_t seed = 0x1234567u;
    while (now_s() - t0 < seconds) {
        /* keep up to 3 batches of 2 dispatches in flight */
        ID3D11DeviceContext_Dispatch(ctx, groups, 1, 1);
        ID3D11DeviceContext_Dispatch(ctx, groups, 1, 1);
        ID3D11DeviceContext_End(ctx, (ID3D11Asynchronous *)q[qi]);
        ID3D11DeviceContext_Flush(ctx);
        disp += 2;
        inflight++;
        qi = (qi + 1) % 3;
        if (inflight == 3) {
            HRESULT hr = wait_query(dev, ctx, q[qi], 10.0);
            inflight--;
            if (FAILED(hr)) {
                printf("{\"event\":\"device_error\",\"hr\":\"%08lX\",\"removedReason\":\"%08lX\",\"t\":%.1f}\n",
                       (unsigned long)hr, (unsigned long)ID3D11Device_GetDeviceRemovedReason(dev), now_s() - t0);
                fflush(stdout);
                exitCode = 3;
                break;
            }
        }
        double t = now_s();
        if (t - tCheck >= 3.0) {
            /* verify integer results of the last dispatch */
            ID3D11DeviceContext_CopyResource(ctx, (ID3D11Resource *)stg, (ID3D11Resource *)bH);
            D3D11_MAPPED_SUBRESOURCE ms;
            HRESULT hr = ID3D11DeviceContext_Map(ctx, (ID3D11Resource *)stg, 0, D3D11_MAP_READ, 0, &ms);
            if (FAILED(hr)) {
                printf("{\"event\":\"device_error\",\"hr\":\"%08lX\",\"phase\":\"readback\",\"t\":%.1f}\n", (unsigned long)hr, t - t0);
                exitCode = 3;
                break;
            }
            const uint32_t *r = (const uint32_t *)ms.pData;
            int bad = 0;
            for (int s = 0; s < 512; s++) {
                uint32_t i = (uint32_t)((s * 2654435761u + (uint32_t)checks * 977u) % threads);
                if (r[i] != expected_hash(i, seed, p.iters)) bad++;
            }
            ID3D11DeviceContext_Unmap(ctx, (ID3D11Resource *)stg, 0);
            checks++;
            mismatches += bad;
            if (bad) { printf("{\"event\":\"compute_error\",\"bad\":%d,\"t\":%.1f}\n", bad, t - t0); fflush(stdout); }
            /* new seed for next round */
            seed = seed * 1664525u + 1013904223u;
            p.seed = seed;
            update_cb(ctx, cb, &p, sizeof p);
            inflight = 0; /* Map synchronised everything */
            tCheck = now_s();
            t = tCheck;
        }
        if (t - tl >= 1.0) {
            double g = (double)(disp - dispLast) * flopPerDispatch / (t - tl) / 1e9;
            dispLast = disp;
            tl = t;
            if (g > peak) peak = g;
            sumG += g; samples++;
            printf("{\"t\":%.1f,\"gflops\":%.0f}\n", t - t0, g);
            fflush(stdout);
        }
    }
    printf("{\"done\":true,\"seconds\":%.1f,\"avgGflops\":%.0f,\"peakGflops\":%.0f,\"checks\":%lld,\"mismatches\":%lld,\"deviceLost\":%s}\n",
           now_s() - t0, samples ? sumG / samples : 0, peak, checks, mismatches, exitCode == 3 ? "true" : "false");
    fflush(stdout);
    return exitCode;
}

static const char *g_fill_hlsl =
    "RWByteAddressBuffer buf : register(u0);\n"
    "cbuffer P : register(b0) { uint seed; uint words; uint chunk; uint pad; };\n"
    "[numthreads(256,1,1)]\n"
    "void main(uint3 id : SV_DispatchThreadID) {\n"
    "  uint base = id.x * 16;\n"
    "  [unroll] for (uint k = 0; k < 16; k++) {\n"
    "    uint w = base + k;\n"
    "    if (w < words) buf.Store(w * 4, ((w * 2654435761u) ^ seed) + chunk * 0x01000193u);\n"
    "  }\n"
    "}\n";

static const char *g_verify_hlsl =
    "RWByteAddressBuffer buf : register(u0);\n"
    "RWByteAddressBuffer errs : register(u1);\n"
    "cbuffer P : register(b0) { uint seed; uint words; uint chunk; uint pad; };\n"
    "[numthreads(256,1,1)]\n"
    "void main(uint3 id : SV_DispatchThreadID) {\n"
    "  uint base = id.x * 16; uint bad = 0;\n"
    "  [unroll] for (uint k = 0; k < 16; k++) {\n"
    "    uint w = base + k;\n"
    "    if (w < words && buf.Load(w * 4) != ((w * 2654435761u) ^ seed) + chunk * 0x01000193u) bad++;\n"
    "  }\n"
    "  if (bad) { uint o; errs.InterlockedAdd(0, bad, o); }\n"
    "}\n";

typedef struct { uint32_t seed, words, chunk, pad; } vram_cb_t;

static int cmd_vram(int targetMB, const char *sel) {
    ID3D11Device *dev = NULL;
    ID3D11DeviceContext *ctx = NULL;
    DXGI_ADAPTER_DESC1 desc;
    int idx = -1;
    if (!make_device(sel, &dev, &ctx, &desc, &idx)) return 2;
    print_adapter(&desc, idx);
    const char *err = NULL;
    ID3D11ComputeShader *fill = compile_cs(dev, g_fill_hlsl, &err);
    ID3D11ComputeShader *ver = fill ? compile_cs(dev, g_verify_hlsl, &err) : NULL;
    if (!fill || !ver) { printf("{\"error\":"); json_str(err); printf("}\n"); return 2; }

    const UINT chunkBytes = 128u << 20;
    const UINT words = chunkBytes / 4;
    int maxChunks = targetMB / 128;
    if (maxChunks < 1) maxChunks = 1;
    if (maxChunks > 256) maxChunks = 256;
    ID3D11Buffer **bufs = (ID3D11Buffer **)calloc(maxChunks, sizeof(void *));
    ID3D11UnorderedAccessView **uavs = (ID3D11UnorderedAccessView **)calloc(maxChunks, sizeof(void *));
    int n = 0;
    for (; n < maxChunks; n++) {
        bufs[n] = make_uav_buffer(dev, chunkBytes, 4, 1, &uavs[n]);
        if (!bufs[n]) break;
    }
    ID3D11UnorderedAccessView *uavE = NULL;
    ID3D11Buffer *bE = make_uav_buffer(dev, 16, 4, 1, &uavE);
    ID3D11Buffer *stg = make_staging(dev, 16);
    ID3D11Buffer *cb = make_cb(dev, sizeof(vram_cb_t));
    D3D11_QUERY_DESC qd = {D3D11_QUERY_EVENT, 0};
    ID3D11Query *q = NULL;
    ID3D11Device_CreateQuery(dev, &qd, &q);
    UINT groups = (words / 16 + 255) / 256;
    unsigned long long errors = 0;
    int passes = 0, lost = 0;
    uint32_t seeds[2] = {0xA5A5A5A5u, 0x5A5A5A5Au};
    double t0 = now_s();
    for (int pass = 0; pass < 2 && !lost; pass++) {
        for (int i = 0; i < n; i++) {
            vram_cb_t p = {seeds[pass], words, (uint32_t)i, 0};
            update_cb(ctx, cb, &p, sizeof p);
            ID3D11DeviceContext_CSSetShader(ctx, fill, NULL, 0);
            ID3D11DeviceContext_CSSetConstantBuffers(ctx, 0, 1, &cb);
            ID3D11DeviceContext_CSSetUnorderedAccessViews(ctx, 0, 1, &uavs[i], NULL);
            ID3D11DeviceContext_Dispatch(ctx, groups, 1, 1);
        }
        ID3D11DeviceContext_End(ctx, (ID3D11Asynchronous *)q);
        if (FAILED(wait_query(dev, ctx, q, 30.0))) { lost = 1; break; }
        for (int i = 0; i < n; i++) {
            vram_cb_t p = {seeds[pass], words, (uint32_t)i, 0};
            UINT zero[4] = {0, 0, 0, 0};
            update_cb(ctx, cb, &p, sizeof p);
            ID3D11DeviceContext_ClearUnorderedAccessViewUint(ctx, uavE, zero);
            ID3D11DeviceContext_CSSetShader(ctx, ver, NULL, 0);
            ID3D11DeviceContext_CSSetConstantBuffers(ctx, 0, 1, &cb);
            ID3D11UnorderedAccessView *two[2] = {uavs[i], uavE};
            ID3D11DeviceContext_CSSetUnorderedAccessViews(ctx, 0, 2, two, NULL);
            ID3D11DeviceContext_Dispatch(ctx, groups, 1, 1);
            ID3D11DeviceContext_CopyResource(ctx, (ID3D11Resource *)stg, (ID3D11Resource *)bE);
            D3D11_MAPPED_SUBRESOURCE ms;
            if (FAILED(ID3D11DeviceContext_Map(ctx, (ID3D11Resource *)stg, 0, D3D11_MAP_READ, 0, &ms))) { lost = 1; break; }
            errors += ((const uint32_t *)ms.pData)[0];
            ID3D11DeviceContext_Unmap(ctx, (ID3D11Resource *)stg, 0);
        }
        if (!lost) passes++;
    }
    printf("{\"done\":true,\"testedMB\":%d,\"requestedMB\":%d,\"passes\":%d,\"errors\":%llu,\"deviceLost\":%s,\"seconds\":%.1f}\n",
           n * 128, targetMB, passes, errors, lost ? "true" : "false", now_s() - t0);
    return lost ? 3 : 0;
}

/* ------------------------------------------------------------------ NVMe */
static uint64_t le64(const BYTE *p) {
    uint64_t v = 0;
    for (int i = 7; i >= 0; i--) v = (v << 8) | p[i];
    return v;
}

static int cmd_nvme(int drive) {
    char path[64];
    snprintf(path, sizeof path, "\\\\.\\PhysicalDrive%d", drive);
    HANDLE h = CreateFileA(path, GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL, OPEN_EXISTING, 0, NULL);
    if (h == INVALID_HANDLE_VALUE)
        h = CreateFileA(path, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL, OPEN_EXISTING, 0, NULL);
    if (h == INVALID_HANDLE_VALUE) { printf("{\"error\":\"open failed\",\"code\":%lu}\n", GetLastError()); return 1; }
    const DWORD logLen = 512;
    DWORD bufLen = FIELD_OFFSET(STORAGE_PROPERTY_QUERY, AdditionalParameters) + sizeof(STORAGE_PROTOCOL_SPECIFIC_DATA) + logLen;
    BYTE *buf = (BYTE *)calloc(1, bufLen);
    STORAGE_PROPERTY_QUERY *q = (STORAGE_PROPERTY_QUERY *)buf;
    STORAGE_PROTOCOL_SPECIFIC_DATA *pd = (STORAGE_PROTOCOL_SPECIFIC_DATA *)q->AdditionalParameters;
    q->PropertyId = StorageDeviceProtocolSpecificProperty;
    q->QueryType = PropertyStandardQuery;
    pd->ProtocolType = ProtocolTypeNvme;
    pd->DataType = NVMeDataTypeLogPage;
    pd->ProtocolDataRequestValue = 2; /* SMART / Health Information */
    pd->ProtocolDataRequestSubValue = 0;
    pd->ProtocolDataOffset = sizeof(STORAGE_PROTOCOL_SPECIFIC_DATA);
    pd->ProtocolDataLength = logLen;
    DWORD ret = 0;
    BOOL ok = DeviceIoControl(h, IOCTL_STORAGE_QUERY_PROPERTY, buf, bufLen, buf, bufLen, &ret, NULL);
    CloseHandle(h);
    if (!ok) { printf("{\"error\":\"nvme log query failed\",\"code\":%lu}\n", GetLastError()); return 1; }
    STORAGE_PROTOCOL_DATA_DESCRIPTOR *dd = (STORAGE_PROTOCOL_DATA_DESCRIPTOR *)buf;
    if (dd->Version != sizeof(STORAGE_PROTOCOL_DATA_DESCRIPTOR) || dd->Size != sizeof(STORAGE_PROTOCOL_DATA_DESCRIPTOR)) {
        printf("{\"error\":\"unexpected descriptor\"}\n");
        return 1;
    }
    const BYTE *s = (const BYTE *)&dd->ProtocolSpecificData + dd->ProtocolSpecificData.ProtocolDataOffset;
    if (dd->ProtocolSpecificData.ProtocolDataOffset < sizeof(STORAGE_PROTOCOL_SPECIFIC_DATA) ||
        dd->ProtocolSpecificData.ProtocolDataLength < logLen) {
        printf("{\"error\":\"short log\"}\n");
        return 1;
    }
    int tempK = s[1] | (s[2] << 8);
    uint64_t duRead = le64(s + 32), duWritten = le64(s + 48);
    printf("{\"criticalWarning\":%u,\"temperatureC\":%d,\"availableSparePct\":%u,\"spareThresholdPct\":%u,"
           "\"percentageUsed\":%u,\"dataReadTB\":%.3f,\"dataWrittenTB\":%.3f,\"powerCycles\":%llu,"
           "\"powerOnHours\":%llu,\"unsafeShutdowns\":%llu,\"mediaErrors\":%llu,\"errorLogEntries\":%llu,"
           "\"warningTempMinutes\":%lu,\"criticalTempMinutes\":%lu}\n",
           s[0], tempK ? tempK - 273 : 0, s[3], s[4], s[5],
           (double)duRead * 512000.0 / 1e12, (double)duWritten * 512000.0 / 1e12,
           (unsigned long long)le64(s + 112), (unsigned long long)le64(s + 128), (unsigned long long)le64(s + 144),
           (unsigned long long)le64(s + 160), (unsigned long long)le64(s + 176),
           (unsigned long)(s[192] | s[193] << 8 | s[194] << 16 | (DWORD)s[195] << 24),
           (unsigned long)(s[196] | s[197] << 8 | s[198] << 16 | (DWORD)s[199] << 24));
    free(buf);
    return 0;
}

/* ------------------------------------------------------------------ disk */
static uint64_t g_rng = 88172645463325252ULL;
static uint64_t xr(void) { g_rng ^= g_rng << 13; g_rng ^= g_rng >> 7; g_rng ^= g_rng << 17; return g_rng; }

typedef struct {
    const WCHAR *path;
    uint64_t fileSize;
    double seconds;
    volatile LONG64 ios;
    uint64_t seed;
} rnd_worker_t;

static DWORD WINAPI rnd_worker(LPVOID arg) {
    rnd_worker_t *w = (rnd_worker_t *)arg;
    HANDLE h = CreateFileW(w->path, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, OPEN_EXISTING,
                           FILE_FLAG_NO_BUFFERING | FILE_FLAG_RANDOM_ACCESS, NULL);
    if (h == INVALID_HANDLE_VALUE) return 1;
    BYTE *b = (BYTE *)VirtualAlloc(NULL, 4096, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
    uint64_t blocks = w->fileSize / 4096, x = w->seed;
    double t0 = now_s();
    while (now_s() - t0 < w->seconds) {
        for (int i = 0; i < 64; i++) {
            x ^= x << 13; x ^= x >> 7; x ^= x << 17;
            LARGE_INTEGER off;
            off.QuadPart = (LONGLONG)((x % blocks) * 4096);
            DWORD got = 0;
            SetFilePointerEx(h, off, NULL, FILE_BEGIN);
            if (!ReadFile(h, b, 4096, &got, NULL) || got != 4096) { CloseHandle(h); return 2; }
            w->ios++;
        }
    }
    VirtualFree(b, 0, MEM_RELEASE);
    CloseHandle(h);
    return 0;
}

static double rnd_test(const WCHAR *path, uint64_t size, int threads, double seconds) {
    rnd_worker_t *w = (rnd_worker_t *)calloc(threads, sizeof(rnd_worker_t));
    HANDLE *h = (HANDLE *)calloc(threads, sizeof(HANDLE));
    double t0 = now_s();
    for (int i = 0; i < threads; i++) {
        w[i].path = path; w[i].fileSize = size; w[i].seconds = seconds; w[i].seed = 0x1234567ULL * (i + 1) + 99;
        h[i] = CreateThread(NULL, 0, rnd_worker, &w[i], 0, NULL);
    }
    WaitForMultipleObjects(threads, h, TRUE, INFINITE);
    double el = now_s() - t0;
    LONG64 ios = 0;
    for (int i = 0; i < threads; i++) { ios += w[i].ios; CloseHandle(h[i]); }
    free(w); free(h);
    return (double)ios / el;
}

typedef struct { const WCHAR *path; uint64_t total; int idx, n; int ok; } seq_worker_t;

static DWORD WINAPI seq_worker(LPVOID arg) {
    seq_worker_t *w = (seq_worker_t *)arg;
    const DWORD blk = 1u << 20; /* 1 MiB blocks, one outstanding read per thread */
    HANDLE h = CreateFileW(w->path, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, OPEN_EXISTING,
                           FILE_FLAG_NO_BUFFERING | FILE_FLAG_SEQUENTIAL_SCAN, NULL);
    if (h == INVALID_HANDLE_VALUE) return 1;
    BYTE *b = (BYTE *)VirtualAlloc(NULL, blk, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
    uint64_t blocks = w->total / blk;
    w->ok = 1;
    for (uint64_t i = (uint64_t)w->idx; i < blocks; i += (uint64_t)w->n) {
        LARGE_INTEGER off;
        off.QuadPart = (LONGLONG)(i * blk);
        DWORD rd = 0;
        SetFilePointerEx(h, off, NULL, FILE_BEGIN);
        if (!ReadFile(h, b, blk, &rd, NULL) || rd != blk) { w->ok = 0; break; }
    }
    VirtualFree(b, 0, MEM_RELEASE);
    CloseHandle(h);
    return 0;
}

/* returns seconds to read the whole file with n parallel readers, or -1 */
static double seq_read_test(const WCHAR *path, uint64_t total, int n) {
    seq_worker_t w[16];
    HANDLE h[16];
    double t0 = now_s();
    for (int i = 0; i < n; i++) {
        w[i].path = path; w[i].total = total; w[i].idx = i; w[i].n = n; w[i].ok = 0;
        h[i] = CreateThread(NULL, 0, seq_worker, &w[i], 0, NULL);
    }
    WaitForMultipleObjects(n, h, TRUE, INFINITE);
    double el = now_s() - t0;
    int ok = 1;
    for (int i = 0; i < n; i++) { ok &= w[i].ok; CloseHandle(h[i]); }
    return ok ? el : -1;
}

/* Command-line argument i as UTF-16. argv[] is in the ANSI code page, which cannot hold
   every character (a Cyrillic or Chinese user name in the TEMP path would break the test). */
static const WCHAR *wide_arg(int i) {
    static LPWSTR *wa = NULL;
    static int wn = 0;
    if (!wa) wa = CommandLineToArgvW(GetCommandLineW(), &wn);
    return (wa && i < wn) ? wa[i] : NULL;
}

static int cmd_disk(const char *dir, int mb) {
    WCHAR wdir[MAX_PATH], path[MAX_PATH];
    const WCHAR *wa = wide_arg(2);
    if (wa) { wcsncpy(wdir, wa, MAX_PATH - 1); wdir[MAX_PATH - 1] = 0; }
    else MultiByteToWideChar(CP_ACP, 0, dir, -1, wdir, MAX_PATH);
    ULARGE_INTEGER freeB;
    if (GetDiskFreeSpaceExW(wdir, &freeB, NULL, NULL) && freeB.QuadPart < (ULONGLONG)mb * 1048576ULL + (5ULL << 30)) {
        printf("{\"error\":\"not enough free space\",\"freeMB\":%llu}\n", (unsigned long long)(freeB.QuadPart >> 20));
        return 1;
    }
    size_t dl = wcslen(wdir);
    while (dl > 0 && (wdir[dl - 1] == L'\\' || wdir[dl - 1] == L'/')) wdir[--dl] = 0;
    _snwprintf(path, MAX_PATH, L"%ls\\lqc_speedtest.tmp", wdir);
    path[MAX_PATH - 1] = 0;
    const DWORD block = 8u << 20;
    BYTE *b = (BYTE *)VirtualAlloc(NULL, block, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
    for (DWORD i = 0; i < block / 8; i++) ((uint64_t *)b)[i] = xr(); /* incompressible */
    uint64_t total = (uint64_t)mb << 20;
    total -= total % block;
    HANDLE h = CreateFileW(path, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, FILE_FLAG_NO_BUFFERING | FILE_FLAG_WRITE_THROUGH, NULL);
    if (h == INVALID_HANDLE_VALUE) { printf("{\"error\":\"cannot create test file\",\"code\":%lu}\n", GetLastError()); return 1; }
    double t0 = now_s();
    uint64_t nb = total / block, qn = nb / 4 ? nb / 4 : 1;
    double tq1 = 0, tq4s = 0;
    for (uint64_t done = 0, bi = 0; done < total; done += block, bi++) {
        DWORD wr = 0;
        if (bi == qn) tq1 = now_s() - t0;
        if (bi == nb - qn) tq4s = now_s() - t0;
        if (!WriteFile(h, b, block, &wr, NULL) || wr != block) {
            CloseHandle(h); DeleteFileW(path);
            printf("{\"error\":\"write failed\",\"code\":%lu}\n", GetLastError());
            return 1;
        }
    }
    FlushFileBuffers(h);
    double wSec = now_s() - t0;
    double qMB = (double)(qn * block >> 20);
    double wFirst = tq1 > 0 ? qMB / tq1 : 0, wLast = (wSec - tq4s) > 0 ? qMB / (wSec - tq4s) : 0;
    CloseHandle(h);

    Sleep(2000); /* let antivirus finish scanning the new file */
    double rSec = 1e30;
    for (int pass = 0; pass < 2; pass++) {
        double s0 = seq_read_test(path, total, 4);
        if (s0 > 0 && s0 < rSec) rSec = s0;
        Sleep(1000);
    }
    double iops1 = rnd_test(path, total, 1, 3.0);
    double iops8 = rnd_test(path, total, 8, 3.0);
    DeleteFileW(path);
    VirtualFree(b, 0, MEM_RELEASE);
    printf("{\"sizeMB\":%llu,\"seqWriteMBs\":%.0f,\"seqReadMBs\":%.0f,\"rand4kQ1T1Iops\":%.0f,\"rand4kQ1T8Iops\":%.0f,"
           "\"rand4kQ1T1MBs\":%.1f,\"rand4kQ1T8MBs\":%.1f,\"writeFirstMBs\":%.0f,\"writeLastMBs\":%.0f,\"quarterMB\":%.0f}\n",
           (unsigned long long)(total >> 20), (double)(total >> 20) / wSec, (double)(total >> 20) / rSec, iops1, iops8,
           iops1 * 4096 / 1048576.0, iops8 * 4096 / 1048576.0, wFirst, wLast, qMB);
    return 0;
}

/* -------------------------------------------------------------- displays */
static int cmd_displays(void) {
    DISPLAY_DEVICEW ad;
    printf("{\"displays\":[");
    int first = 1;
    for (DWORD i = 0;; i++) {
        memset(&ad, 0, sizeof ad);
        ad.cb = sizeof ad;
        if (!EnumDisplayDevicesW(NULL, i, &ad, 0)) break;
        if (!(ad.StateFlags & DISPLAY_DEVICE_ATTACHED_TO_DESKTOP)) continue;
        DEVMODEW cur;
        memset(&cur, 0, sizeof cur);
        cur.dmSize = sizeof cur;
        EnumDisplaySettingsW(ad.DeviceName, ENUM_CURRENT_SETTINGS, &cur);
        DWORD maxW = 0, maxH = 0;
        DWORD rates[64];
        int nr = 0;
        DEVMODEW dm;
        for (DWORD m = 0;; m++) {
            memset(&dm, 0, sizeof dm);
            dm.dmSize = sizeof dm;
            if (!EnumDisplaySettingsW(ad.DeviceName, m, &dm)) break;
            if ((unsigned long long)dm.dmPelsWidth * dm.dmPelsHeight > (unsigned long long)maxW * maxH) {
                maxW = dm.dmPelsWidth; maxH = dm.dmPelsHeight;
            }
        }
        for (DWORD m = 0;; m++) {
            memset(&dm, 0, sizeof dm);
            dm.dmSize = sizeof dm;
            if (!EnumDisplaySettingsW(ad.DeviceName, m, &dm)) break;
            if (dm.dmPelsWidth != maxW || dm.dmPelsHeight != maxH) continue;
            int seen = 0;
            for (int k = 0; k < nr; k++) if (rates[k] == dm.dmDisplayFrequency) seen = 1;
            if (!seen && nr < 64) rates[nr++] = dm.dmDisplayFrequency;
        }
        printf("%s{\"device\":", first ? "" : ",");
        first = 0;
        json_wstr(ad.DeviceName);
        printf(",\"adapter\":");
        json_wstr(ad.DeviceString);
        printf(",\"adapterId\":");
        json_wstr(ad.DeviceID);
        printf(",\"primary\":%s,\"current\":{\"w\":%lu,\"h\":%lu,\"hz\":%lu,\"bpp\":%lu},\"native\":{\"w\":%lu,\"h\":%lu},\"rates\":[",
               (ad.StateFlags & DISPLAY_DEVICE_PRIMARY_DEVICE) ? "true" : "false", cur.dmPelsWidth, cur.dmPelsHeight,
               cur.dmDisplayFrequency, cur.dmBitsPerPel, maxW, maxH);
        for (int k = 0; k < nr; k++) printf("%s%lu", k ? "," : "", rates[k]);
        /* every distinct mode (w,h,hz): NVIDIA DSR / AMD VSR add fake resolutions above the panel's own,
           so the caller picks the refresh rates at the panel's native resolution itself */
        printf("],\"modes\":[");
        {
            static DWORD mw[400], mh[400], mz[400];
            int nm = 0;
            for (DWORD m = 0;; m++) {
                memset(&dm, 0, sizeof dm);
                dm.dmSize = sizeof dm;
                if (!EnumDisplaySettingsW(ad.DeviceName, m, &dm)) break;
                int seen = 0;
                for (int k = 0; k < nm; k++) if (mw[k] == dm.dmPelsWidth && mh[k] == dm.dmPelsHeight && mz[k] == dm.dmDisplayFrequency) { seen = 1; break; }
                if (!seen && nm < 400) { mw[nm] = dm.dmPelsWidth; mh[nm] = dm.dmPelsHeight; mz[nm] = dm.dmDisplayFrequency; nm++; }
            }
            for (int k = 0; k < nm; k++) printf("%s[%lu,%lu,%lu]", k ? "," : "", mw[k], mh[k], mz[k]);
        }
        printf("],\"monitors\":[");
        DISPLAY_DEVICEW mon;
        for (DWORD j = 0;; j++) {
            memset(&mon, 0, sizeof mon);
            mon.cb = sizeof mon;
            if (!EnumDisplayDevicesW(ad.DeviceName, j, &mon, EDD_GET_DEVICE_INTERFACE_NAME)) break;
            printf("%s{\"name\":", j ? "," : "");
            json_wstr(mon.DeviceString);
            printf(",\"interface\":");
            json_wstr(mon.DeviceID);
            printf("}");
        }
        printf("]}");
    }
    printf("],\"targets\":[");
    /* Each active screen: the panel's own preferred (native) mode and how it is connected */
    UINT32 np = 0, nmi = 0;
    if (GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &np, &nmi) == ERROR_SUCCESS && np && np < 64) {
        DISPLAYCONFIG_PATH_INFO *paths = (DISPLAYCONFIG_PATH_INFO *)calloc(np, sizeof *paths);
        DISPLAYCONFIG_MODE_INFO *modes = (DISPLAYCONFIG_MODE_INFO *)calloc(nmi ? nmi : 1, sizeof *modes);
        if (paths && modes && QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, &np, paths, &nmi, modes, NULL) == ERROR_SUCCESS) {
            for (UINT32 i = 0; i < np; i++) {
                DISPLAYCONFIG_SOURCE_DEVICE_NAME sn; memset(&sn, 0, sizeof sn);
                sn.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME; sn.header.size = sizeof sn;
                sn.header.adapterId = paths[i].sourceInfo.adapterId; sn.header.id = paths[i].sourceInfo.id;
                DISPLAYCONFIG_TARGET_DEVICE_NAME tn; memset(&tn, 0, sizeof tn);
                tn.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_TARGET_NAME; tn.header.size = sizeof tn;
                tn.header.adapterId = paths[i].targetInfo.adapterId; tn.header.id = paths[i].targetInfo.id;
                DISPLAYCONFIG_TARGET_PREFERRED_MODE pm; memset(&pm, 0, sizeof pm);
                pm.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_TARGET_PREFERRED_MODE; pm.header.size = sizeof pm;
                pm.header.adapterId = paths[i].targetInfo.adapterId; pm.header.id = paths[i].targetInfo.id;
                DisplayConfigGetDeviceInfo(&sn.header);
                DisplayConfigGetDeviceInfo(&tn.header);
                LONG pr = DisplayConfigGetDeviceInfo(&pm.header);
                double phz = 0, chz = 0;
                const DISPLAYCONFIG_RATIONAL *vr = &pm.targetMode.targetVideoSignalInfo.vSyncFreq;
                if (pr == ERROR_SUCCESS && vr->Denominator) phz = (double)vr->Numerator / vr->Denominator;
                const DISPLAYCONFIG_RATIONAL *cr = &paths[i].targetInfo.refreshRate;
                if (cr->Denominator) chz = (double)cr->Numerator / cr->Denominator;
                printf("%s{\"source\":", i ? "," : "");
                json_wstr(sn.viewGdiDeviceName);
                printf(",\"monitorPath\":");
                json_wstr(tn.monitorDevicePath);
                printf(",\"name\":");
                json_wstr(tn.monitorFriendlyDeviceName);
                printf(",\"tech\":%ld,\"adapterLuid\":\"%08lX_%08lX\",\"currentHz\":%.2f",
                       (long)paths[i].targetInfo.outputTechnology, (unsigned long)paths[i].targetInfo.adapterId.HighPart,
                       (unsigned long)paths[i].targetInfo.adapterId.LowPart, chz);
                if (pr == ERROR_SUCCESS)
                    printf(",\"preferred\":{\"w\":%u,\"h\":%u,\"hz\":%.2f}", pm.width, pm.height, phz);
                printf("}");
            }
        }
        free(paths); free(modes);
    }
    printf("]}\n");
    return 0;
}

/* ------------------------------------------------------------------ gpumon (vendor-neutral GPU sensors) */
/* Temperature, clocks and power share come from the same kernel query Task Manager uses
   (D3DKMTQueryAdapterInfo, WDDM 2.4+ drivers, Windows 10 1803+). Load comes from the
   "GPU Engine" performance counters. Fields the driver does not fill are left out. */
#include <pdh.h>
typedef UINT D3DKMT_HANDLE_;
typedef struct { LUID AdapterLuid; D3DKMT_HANDLE_ hAdapter; } KMT_OPEN_LUID;
typedef struct { D3DKMT_HANDLE_ hAdapter; UINT Type; void *pData; UINT DataSize; } KMT_QAI;
typedef struct { D3DKMT_HANDLE_ hAdapter; } KMT_CLOSE;
typedef struct {
    UINT32 NodeOrdinal; UINT32 PhysicalAdapterIndex;
    ULONGLONG Frequency; ULONGLONG MaxFrequency; ULONGLONG MaxFrequencyOC;
    ULONG Voltage; ULONG VoltageMax; ULONG VoltageMaxOC; ULONGLONG MaxTransitionLatency;
} KMT_NODE_PERF;
typedef struct {
    UINT32 PhysicalAdapterIndex;
    ULONGLONG MemoryFrequency; ULONGLONG MaxMemoryFrequency; ULONGLONG MaxMemoryFrequencyOC;
    ULONGLONG MemoryBandwidth; ULONGLONG PCIEBandwidth;
    ULONG FanRPM; ULONG Power; ULONG Temperature; UCHAR PowerStateOverride;
} KMT_ADAPTER_PERF;
typedef struct { UINT32 PhysicalAdapterIndex; ULONGLONG MaxMemoryBandwidth; ULONGLONG MaxPCIEBandwidth; ULONG MaxFanRPM; ULONG TemperatureMax; ULONG TemperatureWarning; } KMT_ADAPTER_PERFCAPS;
typedef LONG(APIENTRY *PFN_KMT_OPEN)(KMT_OPEN_LUID *);
typedef LONG(APIENTRY *PFN_KMT_QAI)(KMT_QAI *);
typedef LONG(APIENTRY *PFN_KMT_CLOSE)(KMT_CLOSE *);
#define KMTQAITYPE_NODEPERFDATA_ 61
#define KMTQAITYPE_ADAPTERPERFDATA_ 62
#define KMTQAITYPE_ADAPTERPERFDATA_CAPS_ 63

static int cmd_gpumon(double seconds, const char *sel, int interval_ms) {
    DXGI_ADAPTER_DESC1 d; int idx = -1;
    LUID luid; memset(&luid, 0, sizeof luid);
    if (sel && strchr(sel, '_')) {
        unsigned long hi = 0, lo = 0;
        sscanf(sel, "%lx_%lx", &hi, &lo);
        luid.HighPart = (LONG)hi; luid.LowPart = lo;
        memset(&d, 0, sizeof d);
    } else {
        IDXGIAdapter1 *a = pick_adapter(sel, &d, &idx);
        if (!a) { printf("{\"error\":\"no GPU adapter\"}\n"); return 1; }
        IDXGIAdapter1_Release(a);
        luid = d.AdapterLuid;
    }
    HMODULE g = LoadLibraryA("gdi32.dll");
    PFN_KMT_OPEN kOpen = g ? (PFN_KMT_OPEN)(void *)GetProcAddress(g, "D3DKMTOpenAdapterFromLuid") : NULL;
    PFN_KMT_QAI kQuery = g ? (PFN_KMT_QAI)(void *)GetProcAddress(g, "D3DKMTQueryAdapterInfo") : NULL;
    PFN_KMT_CLOSE kClose = g ? (PFN_KMT_CLOSE)(void *)GetProcAddress(g, "D3DKMTCloseAdapter") : NULL;
    KMT_OPEN_LUID op; memset(&op, 0, sizeof op); op.AdapterLuid = luid;
    int kOk = kOpen && kQuery && kOpen(&op) == 0;
    /* engine load: "\GPU Engine(*luid_0x..._0x...*)\Utilization Percentage", summed per engine, busiest engine wins */
    WCHAR want[64];
    swprintf(want, 64, L"luid_0x%08lx_0x%08lx", (unsigned long)luid.HighPart, (unsigned long)luid.LowPart);
    PDH_HQUERY q = NULL; PDH_HCOUNTER c = NULL;
    int pOk = PdhOpenQueryW(NULL, 0, &q) == ERROR_SUCCESS &&
              PdhAddEnglishCounterW(q, L"\\GPU Engine(*)\\Utilization Percentage", 0, &c) == ERROR_SUCCESS;
    if (pOk) PdhCollectQueryData(q);
    printf("{\"gpumon\":true,\"luid\":\"%08lX_%08lX\",\"kmt\":%s,\"pdh\":%s", (unsigned long)luid.HighPart,
           (unsigned long)luid.LowPart, kOk ? "true" : "false", pOk ? "true" : "false");
    if (kOk) {
        KMT_ADAPTER_PERFCAPS caps; memset(&caps, 0, sizeof caps);
        KMT_QAI qi = {op.hAdapter, KMTQAITYPE_ADAPTERPERFDATA_CAPS_, &caps, sizeof caps};
        if (kQuery(&qi) == 0) printf(",\"tempMaxC\":%.1f,\"tempWarnC\":%.1f,\"maxFanRPM\":%lu", caps.TemperatureMax / 10.0, caps.TemperatureWarning / 10.0, caps.MaxFanRPM);
    }
    printf("}\n");
    fflush(stdout);
    double t0 = now_s();
    if (interval_ms < 200) interval_ms = 1000;
    static BYTE pbuf[1 << 20];
    do {
        Sleep(seconds > 0 ? interval_ms : 300);
        printf("{\"t\":%.1f", now_s() - t0);
        if (kOk) {
            KMT_ADAPTER_PERF ap; memset(&ap, 0, sizeof ap);
            KMT_QAI qi = {op.hAdapter, KMTQAITYPE_ADAPTERPERFDATA_, &ap, sizeof ap};
            if (kQuery(&qi) == 0) {
                if (ap.Temperature > 0 && ap.Temperature < 1500) printf(",\"tempC\":%.1f", ap.Temperature / 10.0);
                if (ap.Power > 0 && ap.Power <= 2000) printf(",\"powerPct\":%.1f", ap.Power / 10.0);
                if (ap.FanRPM) printf(",\"fanRPM\":%lu", ap.FanRPM);
                if (ap.MemoryFrequency) printf(",\"memMHz\":%.0f", ap.MemoryFrequency / 1e6);
            }
            ULONGLONG best = 0, bestMax = 0;
            for (UINT32 n = 0; n < 16; n++) {
                KMT_NODE_PERF np2; memset(&np2, 0, sizeof np2); np2.NodeOrdinal = n;
                KMT_QAI qn = {op.hAdapter, KMTQAITYPE_NODEPERFDATA_, &np2, sizeof np2};
                if (kQuery(&qn) != 0) break;
                if (n == 0 || np2.Frequency > best) { if (np2.Frequency > best) best = np2.Frequency; if (np2.MaxFrequency > bestMax) bestMax = np2.MaxFrequency; }
            }
            if (best) printf(",\"clkMHz\":%.0f", best / 1e6);
            if (bestMax) printf(",\"maxClkMHz\":%.0f", bestMax / 1e6);
        }
        if (pOk && PdhCollectQueryData(q) == ERROR_SUCCESS) {
            DWORD sz = sizeof pbuf, cnt = 0;
            if (PdhGetFormattedCounterArrayW(c, PDH_FMT_DOUBLE | PDH_FMT_NOCAP100, &sz, &cnt, (PPDH_FMT_COUNTERVALUE_ITEM_W)pbuf) == ERROR_SUCCESS) {
                PPDH_FMT_COUNTERVALUE_ITEM_W it = (PPDH_FMT_COUNTERVALUE_ITEM_W)pbuf;
                /* sum per engine ("..._eng_N_engtype_X"), across processes */
                static WCHAR eng[64][48]; static double val[64]; int ne = 0;
                for (DWORD k = 0; k < cnt; k++) {
                    if (it[k].FmtValue.CStatus != ERROR_SUCCESS) continue;
                    WCHAR low[256]; wcsncpy(low, it[k].szName, 255); low[255] = 0;
                    for (WCHAR *w = low; *w; w++) *w = towlower(*w);
                    if (!wcsstr(low, want)) continue;
                    const WCHAR *e = wcsstr(low, L"_eng_");
                    if (!e) continue;
                    int f = -1;
                    for (int j = 0; j < ne; j++) if (!wcsncmp(eng[j], e, 47)) { f = j; break; }
                    if (f < 0 && ne < 64) { f = ne++; wcsncpy(eng[f], e, 47); eng[f][47] = 0; val[f] = 0; }
                    if (f >= 0) val[f] += it[k].FmtValue.doubleValue;
                }
                double mx = 0;
                for (int j = 0; j < ne; j++) if (val[j] > mx) mx = val[j];
                printf(",\"util\":%.0f", mx > 100 ? 100 : mx);
            }
        }
        printf("}\n");
        fflush(stdout);
    } while (now_s() - t0 < seconds);
    if (kOk && kClose) { KMT_CLOSE cl = {op.hAdapter}; kClose(&cl); }
    if (q) PdhCloseQuery(q);
    return 0;
}


/* ------------------------------------------------------------------ battery (straight from the battery driver) */
#include <setupapi.h>
#include <batclass.h>
#include <devguid.h>
static int cmd_battery(void) {
    HDEVINFO hdev = SetupDiGetClassDevsW(&GUID_DEVCLASS_BATTERY, NULL, NULL, DIGCF_PRESENT | DIGCF_DEVICEINTERFACE);
    if (hdev == INVALID_HANDLE_VALUE) { printf("{\"error\":\"no battery class\"}\n"); return 1; }
    printf("{\"batteries\":[");
    int found = 0;
    for (DWORD idx = 0; idx < 8; idx++) {
        SP_DEVICE_INTERFACE_DATA did = { sizeof(did) };
        if (!SetupDiEnumDeviceInterfaces(hdev, NULL, &GUID_DEVCLASS_BATTERY, idx, &did)) break;
        DWORD need = 0;
        SetupDiGetDeviceInterfaceDetailW(hdev, &did, NULL, 0, &need, NULL);
        if (!need) continue;
        PSP_DEVICE_INTERFACE_DETAIL_DATA_W pd = (PSP_DEVICE_INTERFACE_DETAIL_DATA_W)LocalAlloc(LPTR, need);
        pd->cbSize = sizeof(*pd);
        if (!SetupDiGetDeviceInterfaceDetailW(hdev, &did, pd, need, &need, NULL)) { LocalFree(pd); continue; }
        HANDLE hb = CreateFileW(pd->DevicePath, GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
        LocalFree(pd);
        if (hb == INVALID_HANDLE_VALUE) continue;
        BATTERY_QUERY_INFORMATION bqi = {0};
        DWORD wait = 0, out = 0;
        if (DeviceIoControl(hb, IOCTL_BATTERY_QUERY_TAG, &wait, sizeof(wait), &bqi.BatteryTag, sizeof(bqi.BatteryTag), &out, NULL) && bqi.BatteryTag) {
            BATTERY_INFORMATION bi = {0};
            bqi.InformationLevel = BatteryInformation;
            if (DeviceIoControl(hb, IOCTL_BATTERY_QUERY_INFORMATION, &bqi, sizeof(bqi), &bi, sizeof(bi), &out, NULL)) {
                WCHAR name[128] = {0}, maker[128] = {0};
                char n8[256] = {0}, m8[256] = {0};
                bqi.InformationLevel = BatteryDeviceName;
                DeviceIoControl(hb, IOCTL_BATTERY_QUERY_INFORMATION, &bqi, sizeof(bqi), name, sizeof(name) - 2, &out, NULL);
                bqi.InformationLevel = BatteryManufactureName;
                DeviceIoControl(hb, IOCTL_BATTERY_QUERY_INFORMATION, &bqi, sizeof(bqi), maker, sizeof(maker) - 2, &out, NULL);
                WideCharToMultiByte(CP_UTF8, 0, name, -1, n8, sizeof(n8), NULL, NULL);
                WideCharToMultiByte(CP_UTF8, 0, maker, -1, m8, sizeof(m8), NULL, NULL);
                for (char *q = n8; *q; q++) if (*q == '"' || *q == '\\' || (unsigned char)*q < 32) *q = ' ';
                for (char *q = m8; *q; q++) if (*q == '"' || *q == '\\' || (unsigned char)*q < 32) *q = ' ';
                BATTERY_WAIT_STATUS bws = {0}; BATTERY_STATUS bs = {0};
                bws.BatteryTag = bqi.BatteryTag;
                long rate = 0; unsigned long cap = 0, volt = 0; int okS = 0;
                if (DeviceIoControl(hb, IOCTL_BATTERY_QUERY_STATUS, &bws, sizeof(bws), &bs, sizeof(bs), &out, NULL)) { okS = 1; rate = bs.Rate; cap = bs.Capacity; volt = bs.Voltage; }
                printf("%s{\"name\":\"%s\",\"maker\":\"%s\",\"designMWh\":%lu,\"fullMWh\":%lu,\"cycles\":%lu,\"relative\":%d,\"chem\":\"%.4s\"",
                       found ? "," : "", n8, m8, bi.DesignedCapacity, bi.FullChargedCapacity, bi.CycleCount,
                       (bi.Capabilities & BATTERY_CAPACITY_RELATIVE) ? 1 : 0, (const char *)bi.Chemistry);
                if (okS) printf(",\"nowMWh\":%lu,\"rateMW\":%ld,\"mV\":%lu,\"power\":%lu", cap, rate, volt, bs.PowerState);
                printf("}");
                found++;
            }
        }
        CloseHandle(hb);
    }
    SetupDiDestroyDeviceInfoList(hdev);
    printf("]}\n");
    return 0;
}

/* ------------------------------------------------------------------ main */
int main(int argc, char **argv) {
    SetErrorMode(SEM_FAILCRITICALERRORS | SEM_NOGPFAULTERRORBOX);
    if (argc < 2) {
        fprintf(stderr, "usage: lqc-helper <cpuinfo|cpu|membw|gpulist|gpu|vram|nvme|disk|displays|battery> ...\n");
        return 1;
    }
    const char *c = argv[1];
    if (!strcmp(c, "cpuinfo")) return cmd_cpuinfo();
    if (!strcmp(c, "cpu")) return cmd_cpu(argc > 2 ? atoi(argv[2]) : 0, argc > 3 ? atof(argv[3]) : 10, argc > 4 ? atoi(argv[4]) : 1000);
    if (!strcmp(c, "membw")) return cmd_membw(argc > 2 ? atof(argv[2]) : 3, argc > 3 ? atoi(argv[3]) : 1024);
    if (!strcmp(c, "gpulist")) return cmd_gpulist();
    if (!strcmp(c, "gpu")) return cmd_gpu(argc > 2 ? atof(argv[2]) : 30, argc > 3 ? argv[3] : "auto");
    if (!strcmp(c, "vram")) return cmd_vram(argc > 2 ? atoi(argv[2]) : 1024, argc > 3 ? argv[3] : "auto");
    if (!strcmp(c, "nvme")) return cmd_nvme(argc > 2 ? atoi(argv[2]) : 0);
    if (!strcmp(c, "disk")) return cmd_disk(argc > 2 ? argv[2] : "C:\\", argc > 3 ? atoi(argv[3]) : 1024);
    if (!strcmp(c, "displays")) return cmd_displays();
    if (!strcmp(c, "battery")) return cmd_battery();
    if (!strcmp(c, "gpumon")) return cmd_gpumon(argc > 2 ? atof(argv[2]) : 0, argc > 3 ? argv[3] : "auto", argc > 4 ? atoi(argv[4]) : 1000);
    fprintf(stderr, "unknown command\n");
    return 1;
}
