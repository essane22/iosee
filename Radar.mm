//
//  Radar.mm —— v8
//
//  修掉 v7 的四个问题：
//    1. 批量读（8KB/次），系统调用从 875万 降到 8750
//    2. 段名用 strcmp 精确匹配，避免 __DATA 误吞 __DATA_CONST
//    3. vtable 接受 __DATA_CONST 和 __TEXT 两个只读段
//    4. 地址上界放宽到 0x700000000
//  另外：每扫 10MB 打一条进度，避免看起来像卡死。
//

#import <Foundation/Foundation.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <mach/mach.h>
#import <mach/vm_map.h>
#import <mach/vm_region.h>
#import <dispatch/dispatch.h>
#import <os/log.h>
#import <math.h>
#import <unistd.h>
#import <string.h>

#define LOG(fmt, ...) do { \
    NSString *__msg = [NSString stringWithFormat:(fmt), ##__VA_ARGS__]; \
    os_log_with_type(OS_LOG_DEFAULT, OS_LOG_TYPE_DEFAULT, \
                     "[Radar] %{public}s", __msg.UTF8String); \
} while (0)

#define ADDR_LO 0x100000000ULL
#define ADDR_HI 0x700000000ULL

static inline bool in_range(uintptr_t a) {
    return a >= ADDR_LO && a < ADDR_HI;
}

static bool safe_read(uintptr_t addr, void *buf, size_t size) {
    if (addr < ADDR_LO) return false;
    vm_size_t out = 0;
    kern_return_t kr = vm_read_overwrite(mach_task_self(), (vm_address_t)addr,
                                         (vm_size_t)size, (vm_address_t)(uintptr_t)buf, &out);
    return kr == KERN_SUCCESS && out == size;
}
static bool safe_ptr(uintptr_t a, uintptr_t *o) { return safe_read(a, o, 8); }
static bool safe_i32(uintptr_t a, int32_t *o)  { return safe_read(a, o, 4); }

// ---- 段信息（精确匹配）----
struct Seg { char name[17]; uintptr_t start, size; };
static struct Seg g_segs[24];
static int g_nseg = 0;
static uintptr_t g_data_start = 0, g_data_size = 0;
static uintptr_t g_ro_start[4] = {0};      // 只读段（可放 vtable）：__DATA_CONST / __TEXT
static uintptr_t g_ro_size[4] = {0};
static int g_nro = 0;

static void dump_segments(void) {
    const struct mach_header_64 *hdr = NULL; intptr_t slide = 0;
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const struct mach_header *h = _dyld_get_image_header(i);
        if (h && h->filetype == MH_EXECUTE) {
            hdr = (const struct mach_header_64 *)h;
            slide = _dyld_get_image_vmaddr_slide(i);
            break;
        }
    }
    if (!hdr) { LOG(@"✗ 找不到主二进制"); return; }

    const uint8_t *p = (const uint8_t *)(hdr + 1);
    for (uint32_t i = 0; i < hdr->ncmds && g_nseg < 24; i++) {
        const struct load_command *lc = (const struct load_command *)p;
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            struct Seg s; memset(&s, 0, sizeof(s));
            memcpy(s.name, seg->segname, 16);
            s.start = (uintptr_t)seg->vmaddr + (uintptr_t)slide;
            s.size  = (uintptr_t)seg->vmsize;
            if (s.size > 0x1000) {
                g_segs[g_nseg++] = s;
                LOG(@"SEG %-16s 0x%lx ~ 0x%lx (%lu KB)", s.name,
                    (unsigned long)s.start, (unsigned long)(s.start + s.size),
                    (unsigned long)(s.size / 1024));
                // 精确匹配（strcmp 而不是 strncmp）
                if (strcmp(s.name, "__DATA") == 0) {
                    g_data_start = s.start; g_data_size = s.size;
                } else if (strcmp(s.name, "__DATA_CONST") == 0 ||
                           strcmp(s.name, "__TEXT") == 0) {
                    if (g_nro < 4) {
                        g_ro_start[g_nro] = s.start;
                        g_ro_size[g_nro]  = s.size;
                        g_nro++;
                    }
                }
            }
        }
        p += lc->cmdsize;
    }
    LOG(@"__DATA: 0x%lx + %lu KB", (unsigned long)g_data_start,
        (unsigned long)(g_data_size / 1024));
    for (int i = 0; i < g_nro; i++)
        LOG(@"只读段#%d: 0x%lx ~ 0x%lx", i,
            (unsigned long)g_ro_start[i],
            (unsigned long)(g_ro_start[i] + g_ro_size[i]));
}

// vtable：8 字节对齐 + 落在任一只有读段内
static bool is_vtable(uintptr_t v) {
    if ((v & 7) != 0) return false;
    for (int i = 0; i < g_nro; i++)
        if (v >= g_ro_start[i] && v < g_ro_start[i] + g_ro_size[i]) return true;
    return false;
}

// ---- 批量扫描 ----
#define CHUNK 8192

static void scan_for_gworld(void) {
    if (!g_data_size) { LOG(@"没有 __DATA"); return; }

    uint8_t buf[CHUNK];
    int printed = 0;
    uintptr_t base = g_data_start;
    uintptr_t end  = g_data_start + g_data_size;
    uintptr_t lastlog = 0;

    while (base + CHUNK <= end && printed < 8) {
        // 进度
        if (base - lastlog >= 10 * 1024 * 1024) {
            LOG(@"  ... 已扫 %lu MB", (unsigned long)((base - g_data_start) / 1024 / 1024));
            lastlog = base;
        }
        if (!safe_read(base, buf, CHUNK)) { base += CHUNK; continue; }

        for (size_t off = 0; off + 8 <= CHUNK; off += 8) {
            uintptr_t p;
            memcpy(&p, buf + off, 8);
            if (!in_range(p)) continue;

            uintptr_t vt = 0;
            if (!safe_ptr(p, &vt)) continue;
            if (!is_vtable(vt)) continue;

            // 统计 UObject 字段
            int ok = 0;
            uintptr_t lvl = 0;
            for (int q = 0x8; q < 0x400; q += 8) {
                uintptr_t v = 0;
                if (!safe_ptr(p + (uintptr_t)q, &v)) continue;
                if (!in_range(v) || (v & 7)) continue;
                uintptr_t svt = 0;
                if (safe_ptr(v, &svt) && is_vtable(svt)) {
                    ok++;
                    if (!lvl) lvl = v;      // 记第一个 UObject 字段
                }
            }
            if (ok < 4) continue;

            printed++;
            LOG(@"---- 候选#%d ----", printed);
            LOG(@"  槽位=0x%lx world=0x%lx vtable=0x%lx UObject字段=%d",
                (unsigned long)(base + off), (unsigned long)p,
                (unsigned long)vt, ok);

            // 列出带 ★ 的字段
            int shown = 0;
            for (int q = 0x8; q < 0x400 && shown < 10; q += 8) {
                uintptr_t v = 0;
                if (!safe_ptr(p + (uintptr_t)q, &v)) continue;
                if (!in_range(v) || (v & 7)) continue;
                uintptr_t svt = 0;
                if (!safe_ptr(v, &svt) || !is_vtable(svt)) continue;
                LOG(@"    +0x%03x -> 0x%lx ★", q, (unsigned long)v);
                shown++;
            }
        }
        base += CHUNK;
    }
    LOG(@"扫描结束：候选 %d 个", printed);
}

__attribute__((constructor))
static void radar_init(void) {
    LOG(@"Radar.dylib v8 已注入 pid=%d", getpid());
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        sleep(15);
        @autoreleasepool {
            dump_segments();
            scan_for_gworld();
        }
        LOG(@"v8 完成");
    });
}
