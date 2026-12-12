//
//  Radar.mm —— v10：零 mach 读取（学 GH 的方式）
//
//  关键改动：
//    · 只用一次 vm_region_64 枚举，把可读区域缓存成数组
//    · 之后所有读取走 memcpy / 直接解引用，不碰任何 mach API
//    · 目的：躲开 ACE 对 vm_read_overwrite / mach_vm_read 的 hook
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <mach-o/dyld.h>
#import <mach/mach.h>
#import <mach/vm_map.h>
#import <mach/vm_region.h>
#import <mach/mach_vm.h>
#import <dispatch/dispatch.h>
#import <os/log.h>
#import <math.h>
#import <unistd.h>
#import <string.h>
#import <signal.h>
#import <setjmp.h>

#define LOG(fmt, ...) do { \
    NSString *__msg = [NSString stringWithFormat:(fmt), ##__VA_ARGS__]; \
    os_log_with_type(OS_LOG_DEFAULT, OS_LOG_TYPE_DEFAULT, \
                     "[Radar] %{public}s", __msg.UTF8String); \
} while (0)

// ============ 区域缓存（唯一一次 mach 调用）============
#define MAX_REGIONS 512
typedef struct { uintptr_t start, end; } Region;
static Region g_regions[MAX_REGIONS];
static int g_regionCount = 0;

static void cache_regions(void) {
    g_regionCount = 0;
    mach_vm_address_t addr = 0;
    mach_vm_size_t size = 0;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t obj = MACH_PORT_NULL;

    while (g_regionCount < MAX_REGIONS) {
        kern_return_t kr = vm_region_64(mach_task_self(),
                                        (vm_address_t *)&addr, (vm_size_t *)&size,
                                        VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info,
                                        &cnt, &obj);
        if (obj != MACH_PORT_NULL) { mach_port_deallocate(mach_task_self(), obj); obj = MACH_PORT_NULL; }
        if (kr != KERN_SUCCESS) break;
        if ((info.protection & VM_PROT_READ) &&
            addr >= 0x100000000ULL && addr < 0x700000000ULL) {
            g_regions[g_regionCount].start = (uintptr_t)addr;
            g_regions[g_regionCount].end   = (uintptr_t)(addr + size);
            g_regionCount++;
        }
        addr += size;
    }
    LOG(@"缓存可读区域 %d 个", g_regionCount);
}

// 地址是否落在已缓存的可读区域（纯内存判断，零系统调用）
static inline bool in_cached(uintptr_t a, size_t len) {
    for (int i = 0; i < g_regionCount; i++) {
        if (a >= g_regions[i].start && a + len <= g_regions[i].end) return true;
        if (g_regions[i].start > a) break;
    }
    return false;
}

// 直接读（无 mach）
static inline bool rd(uintptr_t a, void *out, size_t len) {
    if (!in_cached(a, len)) return false;
    memcpy(out, (const void *)a, len);      // ← 纯内存拷贝
    return true;
}
static inline bool rdptr(uintptr_t a, uintptr_t *o) { return rd(a, o, 8); }
static inline bool rdu32(uintptr_t a, uint32_t *o)  { return rd(a, o, 4); }
static inline bool rdf(uintptr_t a, float *o)       { return rd(a, o, 4); }

// ============ UWorld 定位 ============
static uintptr_t g_world = 0, g_level = 0, g_actors = 0;
static int g_num = 0;

static bool validate(uintptr_t world, uintptr_t *lv, uintptr_t *ac, int *n) {
    uintptr_t level = 0;
    if (!rdptr(world + 0xB8, &level)) return false;
    if (level < 0x100000000ULL || level > 0x700000000ULL) return false;

    uintptr_t actors = 0;
    if (!rdptr(level + 0xA0, &actors)) return false;
    if (actors < 0x100000000ULL || actors > 0x700000000ULL) return false;

    uint32_t num = 0;
    if (!rdu32(level + 0xA8, &num)) return false;
    if (num < 200 || num > 30000) return false;     // 提高到 200，排除登录界面

    uintptr_t seen[16];
    int ns = 0;
    for (int i = 0; i < 16 && i < (int)num; i++) {
        uintptr_t a = 0;
        if (!rdptr(actors + (uintptr_t)i * 8, &a)) return false;
        if (a < 0x100000000ULL || a > 0x700000000ULL) return false;
        for (int k = 0; k < ns; k++) if (seen[k] == a) return false;
        seen[ns++] = a;
    }
    if (ns < 16) return false;
    *lv = level; *ac = actors; *n = (int)num;
    return true;
}

static void scan_all(void) {
    LOG(@"开始扫描（读取方式：memcpy，无 mach）");
    uintptr_t total = 0;
    for (int ri = 0; ri < g_regionCount; ri++) {
        uintptr_t cur = g_regions[ri].start;
        uintptr_t end = g_regions[ri].end;
        size_t chunk = 1024 * 1024;
        static uint8_t buf[1024 * 1024];

        while (cur < end) {
            size_t want = (size_t)((end - cur) < chunk ? (end - cur) : chunk);
            if (want >= 8) {
                memcpy(buf, (const void *)cur, want);
                total += want;
                for (size_t off = 0; off + 8 <= want; off += 8) {
                    uintptr_t p = 0;
                    memcpy(&p, buf + off, 8);
                    if (p < 0x100000000ULL || p > 0x700000000ULL) continue;
                    uintptr_t lv = 0, ac = 0; int n = 0;
                    if (validate(p, &lv, &ac, &n)) {
                        g_world = p; g_level = lv; g_actors = ac; g_num = n;
                        LOG(@"★ 找到 UWorld! 槽位=0x%lx world=0x%lx level=0x%lx actors=%d",
                            (unsigned long)(cur + off), (unsigned long)p,
                            (unsigned long)lv, n);
                        return;
                    }
                }
            }
            cur += want;
        }
    }
    LOG(@"扫描完成 共 %lu MB 未命中", (unsigned long)(total / 1024 / 1024));
}

// ============ 偏移自动标定 ============
// 找到 UWorld 后，扫 Actor 内部找"组件指针"，再扫组件内部找"三连 float"
// 统计命中率最高的组合 = 当前版本的真实偏移

static bool looks_like_coord(float x, float y, float z) {
    if (!isfinite(x) || !isfinite(y) || !isfinite(z)) return false;
    if (fabsf(x) < 100.f && fabsf(y) < 100.f) return false;   // 太小
    if (fabsf(x) > 200000.f || fabsf(y) > 200000.f) return false;
    if (fabsf(z) > 50000.f) return false;
    if (fabsf(z) > (fabsf(x) + fabsf(y) + 1.f)) return false;
    return true;
}

#define MAXCAND 128
static int g_bestActOff = -1, g_bestCompOff = -1;

static void probe_offsets(void) {
    if (!g_world || !g_actors || g_num <= 0) return;

    struct { int ao, co, hits; } cands[MAXCAND];
    int ncand = 0;
    int actChecked = 0;

    for (int i = 0; i < g_num && actChecked < 20; i++) {
        uintptr_t a = 0;
        if (!rdptr(g_actors + (uintptr_t)i * 8, &a)) continue;
        if (a < 0x100000000ULL || a > 0x700000000ULL) continue;
        actChecked++;

        for (int ao = 0x100; ao <= 0x600; ao += 8) {
            uintptr_t comp = 0;
            if (!rdptr(a + (uintptr_t)ao, &comp)) continue;
            if (comp < 0x100000000ULL || comp > 0x700000000ULL) continue;

            for (int co = 0x0; co <= 0x400; co += 4) {
                float x = 0, y = 0, z = 0;
                if (!rdf(comp + (uintptr_t)co, &x)) break;
                if (!rdf(comp + (uintptr_t)co + 4, &y)) continue;
                if (!rdf(comp + (uintptr_t)co + 8, &z)) continue;
                if (!looks_like_coord(x, y, z)) continue;

                int idx = -1;
                for (int k = 0; k < ncand; k++)
                    if (cands[k].ao == ao && cands[k].co == co) { idx = k; break; }
                if (idx >= 0) cands[idx].hits++;
                else if (ncand < MAXCAND) {
                    cands[ncand].ao = ao; cands[ncand].co = co; cands[ncand].hits = 1;
                    ncand++;
                }
                break;   // 同一组件只取第一个命中
            }
        }
    }

    LOG(@"==== 偏移标定: 检查 %d 个 actor, 候选 %d ====", actChecked, ncand);
    for (int i = 0; i < ncand; i++)
        for (int j = i + 1; j < ncand; j++)
            if (cands[j].hits > cands[i].hits) {
                int t = cands[i].hits; cands[i].hits = cands[j].hits; cands[j].hits = t;
                t = cands[i].ao; cands[i].ao = cands[j].ao; cands[j].ao = t;
                t = cands[i].co; cands[i].co = cands[j].co; cands[j].co = t;
            }
    for (int i = 0; i < ncand && i < 8; i++)
        LOG(@"  候选 act+0x%x -> comp+0x%x  命中 %d/%d",
            cands[i].ao, cands[i].co, cands[i].hits, actChecked);

    if (ncand > 0 && cands[0].hits >= actChecked / 2) {
        g_bestActOff = cands[0].ao;
        g_bestCompOff = cands[0].co;
        LOG(@"★ 采用 act+0x%x / comp+0x%x", g_bestActOff, g_bestCompOff);
    }
}

static void dump_players(void) {
    if (!g_world) return;
    int shown = 0;
    int ao = (g_bestActOff >= 0) ? g_bestActOff : 0x260;
    int co = (g_bestCompOff >= 0) ? g_bestCompOff : 0x200;
    for (int i = 0; i < g_num && shown < 20; i++) {
        uintptr_t a = 0;
        if (!rdptr(g_actors + (uintptr_t)i * 8, &a)) continue;
        uintptr_t root = 0;
        if (!rdptr(a + (uintptr_t)ao, &root)) continue;
        if (root < 0x100000000ULL || root > 0x700000000ULL) continue;
        float x = 0, y = 0, z = 0;
        if (!rdf(root + (uintptr_t)co, &x)) continue;
        if (!rdf(root + (uintptr_t)co + 4, &y)) continue;
        if (!rdf(root + (uintptr_t)co + 8, &z)) continue;
        if (!isfinite(x) || !isfinite(y)) continue;
        if (fabsf(x) < 50.f && fabsf(y) < 50.f) continue;
        if (fabsf(x) > 200000.f || fabsf(y) > 200000.f) continue;
        LOG(@"[%3d] actor=0x%lx pos=(%.1f, %.1f, %.1f)", i, (unsigned long)a, x, y, z);
        shown++;
    }
    LOG(@"显示 %d 个 (act+0x%x / comp+0x%x)", shown, ao, co);
}

__attribute__((constructor))
static void radar_init(void) {
    LOG(@"Radar.dylib v10 已注入 pid=%d（零 mach 读取）", getpid());
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        sleep(12);
        cache_regions();
        sleep(3);
        // 循环扫，直到进入对局（actors 数量暴涨）
        for (int round = 0; round < 60 && !g_world; round++) {
            @autoreleasepool { scan_all(); }
            if (!g_world) sleep(8);
        }
        if (g_world) {
            @autoreleasepool { probe_offsets(); }
            for (int i = 0; i < 200; i++) {
                sleep(1);
                @autoreleasepool { dump_players(); }
            }
        }
        LOG(@"v10 结束");
    });
}
