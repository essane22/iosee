//
//  Radar.mm —— 注入到和平精英进程里的坐标读取器
//
//  v2：加入「偏移自动标定」——扫描 Actor 内存，自动找出
//      RootComponent / Location / TeamID 等字段的真实偏移。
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
    NSLog(@"[Radar] %@", __msg); \
    os_log_with_type(OS_LOG_DEFAULT, OS_LOG_TYPE_DEFAULT, \
                     "[Radar] %{public}s", __msg.UTF8String); \
} while (0)

// 旧版偏移（作为参考，标定失败时仍用）
#define OFF_WORLD_LEVEL      0xB8
#define OFF_LEVEL_ACTORS     0xA0
#define OFF_ACT_ROOTCOMP     0x260
#define OFF_RC_LOCATION      0x200

static inline bool in_range(const void *p) {
    uintptr_t a = (uintptr_t)p;
    return a >= 0x100000000ULL && a < 0x400000000ULL;
}

static bool readable_exact(const void *p) {
    if (!in_range(p)) return false;
    vm_address_t addr = (vm_address_t)(uintptr_t)p;
    vm_size_t region_size = 0;
    vm_region_basic_info_data_64_t info;
    mach_port_t object_name = MACH_PORT_NULL;
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    kern_return_t kr = vm_region_64(mach_task_self(), &addr, &region_size,
                                    VM_REGION_BASIC_INFO_64,
                                    (vm_region_info_t)&info, &count, &object_name);
    if (object_name != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), object_name);
    if (kr != KERN_SUCCESS) return false;
    return (info.protection & VM_PROT_READ) != 0;
}

template <typename T>
static inline T rd(const void *base, size_t off) {
    T v = {};
    memcpy(&v, (const char *)base + off, sizeof(T));
    return v;
}

// 判断三个 float 像不像"世界坐标"
// 和平精英地图坐标量级：几百 ~ 十几万
static bool looks_like_location(float x, float y, float z) {
    if (!isfinite(x) || !isfinite(y) || !isfinite(z)) return false;
    if (fabsf(x) < 1.0f && fabsf(y) < 1.0f && fabsf(z) < 1.0f) return false;  // 全 0 附近不算
    if (fabsf(x) > 500000.f || fabsf(y) > 500000.f || fabsf(z) > 100000.f) return false;
    // z 通常远小于 xy（平面地图）
    if (fabsf(z) > (fabsf(x) + fabsf(y) + 1.f)) return false;
    return true;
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

static void *find_u_world(void) {
    uintptr_t start = 0, size = 0;
    if (!data_segment(&start, &size)) return NULL;
    uintptr_t scanned = 0;
    for (uintptr_t addr = start; addr + 8 < start + size; addr += 8) {
        scanned++;
        void *p = *(void **)addr;
        if (!in_range(p)) continue;
        void *level = rd<void *>(p, OFF_WORLD_LEVEL);
        if (!in_range(level)) continue;
        void *actors = rd<void *>(level, OFF_LEVEL_ACTORS);
        int num = rd<int>(level, OFF_LEVEL_ACTORS + 8);
        if (!in_range(actors) || num < 50 || num > 20000) continue;
        if (!readable_exact(p) || !readable_exact(level) || !readable_exact(actors)) continue;
        LOG(@"命中 UWorld 槽位 0x%lx world=%p level=%p actors=%d (扫描 %lu)",
            (unsigned long)addr, p, level, num, (unsigned long)scanned);
        return p;
    }
    LOG(@"未命中 UWorld（共 %lu 项）", (unsigned long)scanned);
    return NULL;
}

// ============ 偏移自动标定 ============
// 拿前 N 个 actor，扫它们的 0x100~0x600 区间找组件指针，
// 再扫组件的 0x0~0x400 找"像坐标"的三连 float。
// 统计哪个 (actor_off, comp_off) 组合命中率最高。

struct Cand {
    int act_off;
    int comp_off;
    int hits;
};

static void probe_offsets(void *world) {
    void *level = rd<void *>(world, OFF_WORLD_LEVEL);
    if (!readable_exact(level)) return;
    void *actors = rd<void *>(level, OFF_LEVEL_ACTORS);
    int num = rd<int>(level, OFF_LEVEL_ACTORS + 8);
    if (!readable_exact(actors) || num <= 0) return;

    const int MAX_ACT = 40;
    const int MAX_CAND = 64;
    static Cand cands[MAX_CAND];
    int ncand = 0;

    int act_checked = 0;
    for (int i = 0; i < num && act_checked < MAX_ACT; i++) {
        void *a = rd<void *>(actors, (size_t)i * 8);
        if (!in_range(a) || !readable_exact(a)) continue;
        act_checked++;

        for (int aoff = 0x100; aoff <= 0x600; aoff += 8) {
            void *comp = rd<void *>(a, (size_t)aoff);
            if (!in_range(comp) || !readable_exact(comp)) continue;
            for (int coff = 0x0; coff <= 0x400; coff += 4) {
                float x = rd<float>(comp, (size_t)coff);
                float y = rd<float>(comp, (size_t)coff + 4);
                float z = rd<float>(comp, (size_t)coff + 8);
                if (!looks_like_location(x, y, z)) continue;
                // 记入候选
                bool found = false;
                for (int k = 0; k < ncand; k++) {
                    if (cands[k].act_off == aoff && cands[k].comp_off == coff) {
                        cands[k].hits++;
                        found = true;
                        break;
                    }
                }
                if (!found && ncand < MAX_CAND) {
                    cands[ncand].act_off = aoff;
                    cands[ncand].comp_off = coff;
                    cands[ncand].hits = 1;
                    ncand++;
                }
                break;   // 同一组件只取第一个命中
            }
        }
    }

    LOG(@"==== 偏移标定（检查了 %d 个 actor）====", act_checked);
    // 简单排序输出
    for (int i = 0; i < ncand; i++) {
        for (int j = i + 1; j < ncand; j++) {
            if (cands[j].hits > cands[i].hits) {
                Cand t = cands[i]; cands[i] = cands[j]; cands[j] = t;
            }
        }
    }
    for (int i = 0; i < ncand && i < 15; i++) {
        LOG(@"  候选 act+0x%x -> comp+0x%x   命中 %d/%d",
            cands[i].act_off, cands[i].comp_off, cands[i].hits, act_checked);
    }

    // 用最佳候选打印几个真实坐标
    if (ncand > 0 && cands[0].hits >= 3) {
        int aoff = cands[0].act_off, coff = cands[0].comp_off;
        LOG(@"==== 用最佳候选 act+0x%x / comp+0x%x 打印坐标 ====", aoff, coff);
        int shown = 0;
        for (int i = 0; i < num && shown < 15; i++) {
            void *a = rd<void *>(actors, (size_t)i * 8);
            if (!in_range(a) || !readable_exact(a)) continue;
            void *comp = rd<void *>(a, (size_t)aoff);
            if (!in_range(comp) || !readable_exact(comp)) continue;
            float x = rd<float>(comp, (size_t)coff);
            float y = rd<float>(comp, (size_t)coff + 4);
            float z = rd<float>(comp, (size_t)coff + 8);
            if (!looks_like_location(x, y, z)) continue;
            LOG(@"[%3d] actor=%p pos=(%.2f, %.2f, %.2f)", i, a, x, y, z);
            shown++;
        }
    }
}

static void radar_tick(void) {
    static void *s_world = NULL;
    static int tick = 0;
    tick++;
    if (!s_world || !readable_exact(s_world)) {
        s_world = find_u_world();
        if (!s_world) return;
    }
    if (tick % 5 == 0) {          // 每 10 秒标定一次
        probe_offsets(s_world);
    }
}

__attribute__((constructor))
static void radar_init(void) {
    LOG(@"Radar.dylib v2 已注入 pid=%d", getpid());
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        for (int i = 0; i < 60; i++) {
            sleep(2);
            @autoreleasepool {
                radar_tick();
            }
        }
        LOG(@"扫描循环结束");
    });
}
