//
//  Radar.mm —— v3：安全读取版
//
//  v2 崩溃原因：probe_offsets 里直接解引用 actor+off / comp+off，
//  一旦跨到未映射页就 SIGSEGV。v3 全部改用 vm_read_overwrite，
//  它失败只返回错误码，不会崩进程。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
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

// UWorld 定位用的旧偏移（这两个是稳的，日志已验证）
#define OFF_WORLD_LEVEL      0xB8
#define OFF_LEVEL_ACTORS     0xA0

static inline bool in_range(uintptr_t a) {
    return a >= 0x100000000ULL && a < 0x400000000ULL;
}

// 安全读：失败返回 false，绝不崩溃
static bool safe_read(uintptr_t addr, void *buf, size_t size) {
    if (!in_range(addr)) return false;
    vm_size_t out = 0;
    kern_return_t kr = vm_read_overwrite(mach_task_self(), (vm_address_t)addr,
                                         (vm_size_t)size, (vm_address_t)(uintptr_t)buf, &out);
    return kr == KERN_SUCCESS && out == size;
}

static bool safe_ptr(uintptr_t addr, void **out) {
    return safe_read(addr, out, sizeof(void *));
}

static bool safe_u32(uintptr_t addr, uint32_t *out) {
    return safe_read(addr, out, sizeof(uint32_t));
}

static bool safe_f32(uintptr_t addr, float *out) {
    return safe_read(addr, out, sizeof(float));
}

static bool data_segment(uintptr_t *out_start, uintptr_t *out_size) {
    const struct mach_header_64 *hdr = NULL;
    intptr_t slide = 0;
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const struct mach_header *h = _dyld_get_image_header(i);
        if (h && h->filetype == MH_EXECUTE) {
            hdr = (const struct mach_header_64 *)h;
            slide = _dyld_get_image_vmaddr_slide(i);
            break;
        }
    }
    if (!hdr) return false;
    const uint8_t *p = (const uint8_t *)(hdr + 1);
    for (uint32_t i = 0; i < hdr->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)p;
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            char name[17]; memset(name, 0, sizeof(name));
            memcpy(name, seg->segname, 16);
            if (strncmp(name, "__DATA", 6) == 0 && seg->vmsize > 0x1000) {
                *out_start = (uintptr_t)seg->vmaddr + (uintptr_t)slide;
                *out_size = (uintptr_t)seg->vmsize;
                return true;
            }
        }
        p += lc->cmdsize;
    }
    return false;
}

static uintptr_t g_world = 0;
static uintptr_t g_actors = 0;
static int g_num = 0;

static bool find_u_world(void) {
    uintptr_t start = 0, size = 0;
    if (!data_segment(&start, &size)) { LOG(@"没找到 __DATA 段"); return false; }

    uintptr_t scanned = 0;
    for (uintptr_t addr = start; addr + 8 < start + size; addr += 8) {
        scanned++;
        uintptr_t p = 0;
        if (!safe_ptr(addr, (void **)&p)) continue;
        if (!in_range(p)) continue;

        uintptr_t level = 0;
        if (!safe_ptr(p + OFF_WORLD_LEVEL, (void **)&level)) continue;
        if (!in_range(level)) continue;

        uintptr_t actors = 0;
        if (!safe_ptr(level + OFF_LEVEL_ACTORS, (void **)&actors)) continue;
        uint32_t num = 0;
        if (!safe_u32(level + OFF_LEVEL_ACTORS + 8, &num)) continue;
        if (!in_range(actors) || num < 50 || num > 20000) continue;

        // 验证前 3 个 actor 的指针合理
        int okcnt = 0;
        for (int k = 0; k < 3 && k < (int)num; k++) {
            uintptr_t a = 0;
            if (!safe_ptr(actors + k * 8, (void **)&a)) break;
            if (in_range(a)) okcnt++;
        }
        if (okcnt < 2) continue;

        g_world = p; g_actors = actors; g_num = (int)num;
        LOG(@"命中 UWorld 槽位 0x%lx world=0x%lx level=0x%lx actors=%u (扫描 %lu)",
            (unsigned long)addr, (unsigned long)p, (unsigned long)level,
            num, (unsigned long)scanned);
        return true;
    }
    LOG(@"未命中 UWorld（共 %lu 项）", (unsigned long)scanned);
    return false;
}

// 三个 float 像不像世界坐标
static bool looks_like_location(float x, float y, float z) {
    if (!isfinite(x) || !isfinite(y) || !isfinite(z)) return false;
    if (fabsf(x) < 10.f && fabsf(y) < 10.f && fabsf(z) < 10.f) return false;  // 全 0 附近
    if (fabsf(x) > 500000.f || fabsf(y) > 500000.f || fabsf(z) > 100000.f) return false;
    if (fabsf(z) > (fabsf(x) + fabsf(y) + 1.f)) return false;
    return true;
}

#define MAX_CAND 96
struct Cand { int act_off; int comp_off; int hits; };

static Cand g_cands[MAX_CAND];
static int g_ncand = 0;
static int g_best_act = -1, g_best_comp = -1, g_best_hits = 0;

static void probe_offsets(void) {
    if (!g_world || !g_actors || g_num <= 0) return;

    g_ncand = 0;
    g_best_act = g_best_comp = -1;
    g_best_hits = 0;

    const int MAX_ACT = 12;
    int act_checked = 0;

    for (int i = 0; i < g_num && act_checked < MAX_ACT; i++) {
        uintptr_t a = 0;
        if (!safe_ptr(g_actors + (uintptr_t)i * 8, (void **)&a)) continue;
        if (!in_range(a)) continue;
        act_checked++;

        for (int aoff = 0x80; aoff <= 0x500; aoff += 8) {
            uintptr_t comp = 0;
            if (!safe_ptr(a + (uintptr_t)aoff, (void **)&comp)) continue;
            if (!in_range(comp)) continue;

            for (int coff = 0x0; coff <= 0x300; coff += 4) {
                float x = 0, y = 0, z = 0;
                if (!safe_f32(comp + (uintptr_t)coff, &x)) break;
                if (!safe_f32(comp + (uintptr_t)coff + 4, &y)) continue;
                if (!safe_f32(comp + (uintptr_t)coff + 8, &z)) continue;
                if (!looks_like_location(x, y, z)) continue;

                int idx = -1;
                for (int k = 0; k < g_ncand; k++) {
                    if (g_cands[k].act_off == aoff && g_cands[k].comp_off == coff) {
                        idx = k; break;
                    }
                }
                if (idx >= 0) {
                    g_cands[idx].hits++;
                } else if (g_ncand < MAX_CAND) {
                    g_cands[g_ncand].act_off = aoff;
                    g_cands[g_ncand].comp_off = coff;
                    g_cands[g_ncand].hits = 1;
                    g_ncand++;
                }
                break;   // 同一组件只取第一个命中
            }
        }
    }

    LOG(@"==== 标定: 检查 %d 个 actor, 候选 %d 个 ====", act_checked, g_ncand);

    // 排序取前 8
    for (int i = 0; i < g_ncand; i++)
        for (int j = i + 1; j < g_ncand; j++)
            if (g_cands[j].hits > g_cands[i].hits) {
                Cand t = g_cands[i]; g_cands[i] = g_cands[j]; g_cands[j] = t;
            }

    for (int i = 0; i < g_ncand && i < 8; i++)
        LOG(@"  候选 act+0x%x -> comp+0x%x  命中 %d/%d",
            g_cands[i].act_off, g_cands[i].comp_off, g_cands[i].hits, act_checked);

    if (g_ncand > 0 && g_cands[0].hits >= 3) {
        g_best_act = g_cands[0].act_off;
        g_best_comp = g_cands[0].comp_off;
        g_best_hits = g_cands[0].hits;
        LOG(@"★ 采用 act+0x%x / comp+0x%x (命中 %d/%d)",
            g_best_act, g_best_comp, g_best_hits, act_checked);
    }
}

static void dump_best(void) {
    if (g_best_act < 0 || !g_actors) return;
    LOG(@"==== 按 act+0x%x / comp+0x%x 打印坐标 ====", g_best_act, g_best_comp);
    int shown = 0;
    for (int i = 0; i < g_num && shown < 15; i++) {
        uintptr_t a = 0;
        if (!safe_ptr(g_actors + (uintptr_t)i * 8, (void **)&a)) continue;
        if (!in_range(a)) continue;
        uintptr_t comp = 0;
        if (!safe_ptr(a + (uintptr_t)g_best_act, (void **)&comp)) continue;
        if (!in_range(comp)) continue;
        float x = 0, y = 0, z = 0;
        if (!safe_f32(comp + (uintptr_t)g_best_comp, &x)) continue;
        if (!safe_f32(comp + (uintptr_t)g_best_comp + 4, &y)) continue;
        if (!safe_f32(comp + (uintptr_t)g_best_comp + 8, &z)) continue;
        if (!looks_like_location(x, y, z)) continue;
        LOG(@"[%3d] actor=0x%lx pos=(%.2f, %.2f, %.2f)",
            i, (unsigned long)a, x, y, z);
        shown++;
    }
    LOG(@"==== 显示 %d 个 ====", shown);
}

static void radar_tick(void) {
    static int tick = 0;
    tick++;
    if (!g_world) {
        if (!find_u_world()) return;
    }
    if (g_best_act < 0) {
        if (tick % 3 == 0) probe_offsets();   // 每 6 秒标定一次
    } else {
        dump_best();
    }
}

__attribute__((constructor))
static void radar_init(void) {
    LOG(@"Radar.dylib v3 已注入 pid=%d", getpid());
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        for (int i = 0; i < 90; i++) {
            sleep(2);
            @autoreleasepool { radar_tick(); }
        }
        LOG(@"循环结束");
    });
}
