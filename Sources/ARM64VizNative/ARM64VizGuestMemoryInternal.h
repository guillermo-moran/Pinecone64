#ifndef ARM64VIZ_GUEST_MEMORY_INTERNAL_H
#define ARM64VIZ_GUEST_MEMORY_INTERNAL_H

#include "ARM64VizNative.h"

#include <stddef.h>
#include <stdatomic.h>
#include <stdint.h>

enum {
    AVZ_FAST_TLB_SET_COUNT = 4096,
    AVZ_FAST_TLB_WAY_COUNT = 4,
    AVZ_FAST_TLB_ENTRY_COUNT =
        AVZ_FAST_TLB_SET_COUNT * AVZ_FAST_TLB_WAY_COUNT,
    AVZ_FAST_INSTRUCTION_TLB_SET_COUNT = 4096,
    AVZ_FAST_INSTRUCTION_TLB_ENTRY_COUNT =
        AVZ_FAST_INSTRUCTION_TLB_SET_COUNT * AVZ_FAST_TLB_WAY_COUNT,
    AVZ_FAST_DATA_HOT_COUNT = 1024,
    AVZ_FAST_INSTRUCTION_HOT_COUNT = 16,
    AVZ_FAST_COUNTER_POLL_INTERVAL = 1024,
    AVZ_TLBI_JOURNAL_COUNT = 64,
    AVZ_TLBI_VA_SLOT_COUNT = 4096,
    AVZ_GUEST_MEMORY_LOCK_STRIPE_COUNT = 4096,
    AVZ_FAST_DIRTY_HOT_COUNT = 4096,
    AVZ_EXCLUSIVE_GRANULE_SHIFT = 4,
    AVZ_EXCLUSIVE_SLOT_SCALE = 8,
    AVZ_EXCLUSIVE_MINIMUM_SLOT_COUNT = 8192,
    AVZ_FAST_PAGE_SHIFT = 12,
    AVZ_FAST_PAGE_SIZE = 1 << AVZ_FAST_PAGE_SHIFT,
    AVZ_GUEST_PAGE_OBSERVATION_HOST = 1u << 0,
    AVZ_GUEST_PAGE_OBSERVATION_BULK_READER = 1u << 1,
    AVZ_GUEST_PAGE_OBSERVATION_EXCLUSIVE = 1u << 2
};

typedef struct {
    uint64_t virtual_page;
    uint64_t physical_page;
    uint8_t *host_page;
    uint16_t contiguous_span;
    /* Certified by cold translation for this backing and generation. A
     * non-sentinel index means host_page starts at that aligned RAM page;
     * contiguous_span proves the remaining valid bytes (including RAM tails).
     * UINT32_MAX retains the general offset/bounds proof for unaligned RAM. */
    uint32_t ram_page_index;
    uint64_t context_tag;
    uint64_t generation;
    uint64_t tlbi_epoch;
    uint16_t asid;
    uint8_t global;
    /* Zero means unknown (callback mapping); otherwise includes block/contiguous extent. */
    uint8_t leaf_shift;
    uint8_t valid;
} AVZNativeFastTLBEntry;

typedef struct {
    uint64_t page;
    uint64_t epoch;
    uint8_t valid;
} AVZNativeDirtyHotEntry;

struct AVZGuestMemory {
    uint8_t *bytes;
    size_t size;
    _Atomic uint64_t *page_epochs;
    _Atomic uint64_t *page_write_generations;
    _Atomic uint64_t *page_exclusive_observation_epochs;
    _Atomic uint8_t *host_page_observations;
    _Atomic uint8_t *bulk_read_page_observations;
    _Atomic uint8_t *page_observation_flags;
    _Atomic uint64_t *exclusive_write_generations;
    _Atomic uint8_t *exclusive_observations;
    size_t exclusive_slot_count;
    size_t exclusive_slot_mask;
    size_t page_count;
    _Atomic uint64_t current_epoch;
    _Atomic uint64_t current_write_generation;
    /* Isolate read-mostly code validation from write tickets and TLBI traffic.
     * Padding works for cache lines <=128 bytes without over-aligning calloc. */
    unsigned char code_epoch_pad_before[128];
    _Atomic uint64_t code_mutation_epoch;
    unsigned char code_epoch_pad_after[128];
    _Atomic uint64_t translation_epoch;
    atomic_flag translation_lock;
    AVZNativeTLBI translation_journal[AVZ_TLBI_JOURNAL_COUNT];
    _Atomic uint64_t exclusive_reads;
    _Atomic uint64_t exclusive_nonzero_reads;
    _Atomic uint64_t exclusive_write_successes;
    _Atomic uint64_t exclusive_write_conflicts;
    atomic_flag *page_locks;
    _Atomic uint8_t *code_page_bits;
};

_Static_assert(offsetof(struct AVZGuestMemory, code_mutation_epoch) -
    offsetof(struct AVZGuestMemory, current_write_generation) >= 128,
    "code epoch must be isolated from write tickets");
_Static_assert(offsetof(struct AVZGuestMemory, translation_epoch) -
    offsetof(struct AVZGuestMemory, code_mutation_epoch) >= 128,
    "code epoch must be isolated from translation writes");

struct AVZNativeMemoryFastPath {
    /* Group the fields read on every direct RAM hit ahead of the large TLBs. */
    uint8_t *ram;
    AVZGuestMemory *guest_memory;
    uint64_t observed_shared_translation_epoch;
    uint64_t hot_translation_generation;
    uint64_t translation_context_tags[4];
    uint8_t detailed_statistics_enabled;
    uint64_t ram_base;
    uint64_t ram_size;
    AVZNativeBlockCache *block_cache;
    void *slow_context;
    AVZNativeMemoryTranslateRAMCallback translate_ram;
    AVZNativeMemoryTranslateRAMCallback translate_instruction_ram;
    AVZNativeMemoryTranslationFaultCallback report_translation_fault;
    AVZNativeMemoryReadCallback slow_read;
    AVZNativeMemoryWriteCallback slow_write;
    AVZNativePhysicalMemoryReadCallback read_physical;
    AVZNativePhysicalMemoryWriteCallback write_physical;
    AVZNativeMemoryCanAccessCallback slow_can_access;
    AVZNativeMemoryFillCallback slow_fill;
    AVZNativeSystemRegisterReadCallback slow_read_system_register;
    AVZNativeSystemRegisterWriteCallback slow_write_system_register;
    AVZNativeSystemInstructionCallback slow_execute_system_instruction;
    AVZNativeExceptionReturnCallback slow_exception_return;
    AVZNativeSynchronousExceptionCallback slow_synchronous_exception;
    AVZNativeWaitCallback slow_wait;
    AVZNativeFastTLBEntry read_hot[AVZ_FAST_DATA_HOT_COUNT];
    AVZNativeFastTLBEntry write_hot[AVZ_FAST_DATA_HOT_COUNT];
    AVZNativeFastTLBEntry instruction_hot[AVZ_FAST_INSTRUCTION_HOT_COUNT];
    AVZNativeDirtyHotEntry dirty_hot[AVZ_FAST_DIRTY_HOT_COUNT];
    AVZNativeFastTLBEntry read_tlb[AVZ_FAST_TLB_ENTRY_COUNT];
    AVZNativeFastTLBEntry write_tlb[AVZ_FAST_TLB_ENTRY_COUNT];
    AVZNativeFastTLBEntry
        instruction_tlb[AVZ_FAST_INSTRUCTION_TLB_ENTRY_COUNT];
    uint8_t read_replacement[AVZ_FAST_TLB_SET_COUNT];
    uint8_t write_replacement[AVZ_FAST_TLB_SET_COUNT];
    uint8_t instruction_replacement[AVZ_FAST_INSTRUCTION_TLB_SET_COUNT];
    uint8_t instruction_hot_replacement;
    AVZNativeThreadRegisterState thread_registers;
    AVZNativeArchitecturalState architectural_state;
    AVZNativeCounterClock counter_clock;
    uint64_t counter_refresh_instructions;
    AVZNativeStage1TranslationState translation_state;
    uint64_t low_translation_context_hash;
    uint64_t high_translation_context_hash;
    uint64_t translation_generation;
    uint64_t tlbi_epoch;
    uint64_t asid_tlbi_epochs[65536];
    uint64_t va_asid_tlbi_epochs[AVZ_TLBI_VA_SLOT_COUNT];
    uint64_t va_all_tlbi_epochs[AVZ_TLBI_VA_SLOT_COUNT];
    uint64_t va_global_tlbi_epochs[AVZ_TLBI_VA_SLOT_COUNT];
    uint16_t translation_asid;
    uint8_t native_translation_enabled;
    uint8_t translation_fault_pending;
    uint8_t direct_bulk_mapping_enabled;
    uint8_t exclusive_expected_valid;
    uint8_t exclusive_expected_width;
    uint8_t exclusive_expected_count;
    uint64_t exclusive_expected_address;
    uint64_t exclusive_expected_first;
    uint64_t exclusive_expected_second;
    AVZNativeMemoryFastPathStatistics statistics;
    /* Owner-private reuse hint for instruction-hot promotion. Every hit still
     * proves page/context/generation. */
    uint8_t instruction_hot_last_hit;
    uint8_t flat_ram;
    uint8_t flat_fault_pending;
    uint16_t dc_zva_bytes;
    uint64_t flat_fault_address;
};

/* Validate a committed flat-memory transfer before splitting it into parts.
 * VM paths perform their own MMU/device checks. Never latch speculative probes. */
static inline int avz_flat_check_access(
    AVZNativeMemoryFastPath *path, uint64_t address, size_t size, size_t alignment
) {
    if (!path || !path->flat_ram) return 1;
    if ((address & (alignment - 1u)) == 0 && address >= path->ram_base &&
        size <= path->ram_size && address - path->ram_base <= path->ram_size - size)
        return 1;
    if (!path->flat_fault_pending) path->flat_fault_address = address;
    path->flat_fault_pending = 1;
    return 0;
}

static inline uint64_t avz_guest_memory_load_code_epoch(const AVZGuestMemory *memory) {
    return memory == NULL ? 0 : atomic_load_explicit(
        &memory->code_mutation_epoch, memory_order_acquire);
}

int avz_native_fast_revalidate_tlb_entry(
    AVZNativeMemoryFastPath *fast_path, AVZNativeFastTLBEntry *entry
);

int avz_native_fast_write_observed_ram(AVZNativeMemoryFastPath *fast_path,
    uint8_t *host_address, uint64_t physical_address, uint8_t width,
    uint64_t value, int pair, uint64_t second, uint8_t observations);

int avz_native_fast_try_dc_zva(AVZNativeMemoryFastPath *fast_path,
    uint64_t address, size_t byte_count);

static inline uint8_t avz_native_stage1_uses_ttbr1(
    const AVZNativeStage1TranslationState *state,
    uint64_t virtual_address
) {
    uint8_t range_from_bit_55 = (uint8_t)((virtual_address >> 55) & 1u);
    unsigned tbi_bit = range_from_bit_55 ? 38u : 37u;
    if (((state->tcr_el1 >> tbi_bit) & 1u) != 0) {
        return range_from_bit_55;
    }
    return (uint8_t)(virtual_address >> 63);
}

/* Once TCR is fixed, only VA[63] and VA[55] can affect the TTBR selection.
 * Callback translation uses tag zero in all four slots. The TLB key still
 * includes the entire virtual page, including the top byte. */
static inline uint64_t avz_fast_translation_context_tag(
    const AVZNativeMemoryFastPath *fast_path, uint64_t virtual_address
) {
    unsigned slot = (unsigned)((virtual_address >> 63) | ((virtual_address >> 54) & 2u));
    return fast_path->translation_context_tags[slot];
}

static inline int avz_native_fast_tlb_entry_is_current(
    AVZNativeMemoryFastPath *fast_path, AVZNativeFastTLBEntry *entry
) {
    if (!entry->global && entry->asid != fast_path->translation_asid) return 0;
    return entry->tlbi_epoch == fast_path->tlbi_epoch ||
        avz_native_fast_revalidate_tlb_entry(fast_path, entry);
}

/*
 * Complete an ordinary RAM load in the CPU translation unit when its direct
 * TLB entry proves that no slow-path behavior is required. Returning zero is
 * not a guest fault: it asks the caller to use avz_native_fast_memory_read(),
 * which handles misses, MMIO, observers, unaligned accesses, and faults.
 * For loads and stores, contiguous_span is at most one guest page. Checking
 * the entire transfer against it proves both page and RAM tail bounds.
 */
#if defined(__clang__) || defined(__GNUC__)
__attribute__((always_inline))
#endif
static inline int avz_native_fast_memory_try_read_hot_impl(
    AVZNativeMemoryFastPath *fast_path,
    uint64_t virtual_address,
    uint8_t width,
    uint64_t *value,
    uint64_t *second
) {
    if (fast_path == NULL || value == NULL || fast_path->ram == NULL ||
        (width != 4 && width != 8 && (second || (width != 1 && width != 2)))) {
        return 0;
    }

    AVZGuestMemory *memory = fast_path->guest_memory;
    if (memory != NULL) {
        const uint64_t shared_epoch = atomic_load_explicit(
            &memory->translation_epoch, memory_order_relaxed);
        if (shared_epoch != fast_path->observed_shared_translation_epoch)
            return 0;
    }

    const uint64_t page_offset =
        virtual_address & (AVZ_FAST_PAGE_SIZE - 1u);
    const size_t byte_count = second ? 2u * width : width;

    const uint64_t virtual_page = virtual_address >> AVZ_FAST_PAGE_SHIFT;
    const uint64_t context_tag = avz_fast_translation_context_tag(fast_path, virtual_address);
    const size_t hot_index = (size_t)(
        (virtual_page ^ (context_tag >> AVZ_FAST_PAGE_SHIFT)) &
        (AVZ_FAST_DATA_HOT_COUNT - 1u));
    AVZNativeFastTLBEntry *entry = &fast_path->read_hot[hot_index];
    if (!entry->valid ||
        entry->generation != fast_path->hot_translation_generation ||
        entry->contiguous_span < page_offset + byte_count ||
        entry->virtual_page != virtual_page ||
        entry->context_tag != context_tag || entry->host_page == NULL) {
        return 0;
    }

    size_t page = entry->ram_page_index;
    if (page == UINT32_MAX) {
        /* A biased mapping may place the elements in different RAM pages. */
        if (second) return 0;
        if (entry->physical_page < fast_path->ram_base) return 0;
        const uint64_t ram_page_offset = entry->physical_page - fast_path->ram_base;
        if (ram_page_offset > fast_path->ram_size ||
            page_offset > fast_path->ram_size - ram_page_offset ||
            width > fast_path->ram_size - ram_page_offset - page_offset) return 0;
        page = (size_t)(ram_page_offset + page_offset) >> AVZ_FAST_PAGE_SHIFT;
    }
    if (memory != NULL && memory->page_observation_flags != NULL) {
        if (page >= memory->page_count ||
            (atomic_load_explicit(
                &memory->page_observation_flags[page],
                memory_order_acquire) &
             AVZ_GUEST_PAGE_OBSERVATION_HOST) != 0) {
            return 0;
        }
    }

    const uint8_t *host_address = entry->host_page + page_offset;
    const uintptr_t host_value = (uintptr_t)host_address;
    switch (width) {
    case 1:
        *value = __atomic_load_n(host_address, __ATOMIC_RELAXED);
        break;
    case 2:
        if ((host_value & 1u) != 0)
            return 0;
        *value = __atomic_load_n(
            (const uint16_t *)host_address, __ATOMIC_RELAXED);
        break;
    case 4:
        if ((host_value & 3u) != 0)
            return 0;
        *value = __atomic_load_n(
            (const uint32_t *)host_address, __ATOMIC_RELAXED);
        if (second)
            *second = __atomic_load_n(
                (const uint32_t *)(host_address + 4), __ATOMIC_RELAXED);
        break;
    case 8:
        if ((host_value & 7u) != 0)
            return 0;
        *value = __atomic_load_n(
            (const uint64_t *)host_address, __ATOMIC_RELAXED);
        if (second)
            *second = __atomic_load_n(
                (const uint64_t *)(host_address + 8), __ATOMIC_RELAXED);
        break;
    default:
        return 0;
    }

    if (fast_path->detailed_statistics_enabled) {
        fast_path->statistics.read_tlb_hits++;
        fast_path->statistics.read_hits += second ? 2 : 1;
    }
    return 1;
}

#if defined(__clang__) || defined(__GNUC__)
__attribute__((always_inline))
#endif
static inline int avz_native_fast_memory_try_read_hot(
    AVZNativeMemoryFastPath *fast_path, uint64_t address, uint8_t width,
    uint64_t *value
) {
    return avz_native_fast_memory_try_read_hot_impl(
        fast_path, address, width, value, NULL);
}

/*
 * A TLB-hit store to ordinary data RAM has already proved that no host,
 * retained DMA reader, or exclusive observer can race the access. Keep its
 * dirty-page bookkeeping in this translation unit as well. Executable pages
 * still use the complete commit path so decoded-code generations and block
 * cache invalidation remain exact.
 */
#if defined(__clang__) || defined(__GNUC__)
__attribute__((always_inline))
#endif
static inline void avz_native_fast_memory_commit_unobserved_write_hot(
    AVZNativeMemoryFastPath *fast_path,
    AVZGuestMemory *memory,
    size_t page,
    uint64_t physical_address,
    size_t byte_count
) {
    if (fast_path == NULL || memory == NULL ||
        memory->page_epochs == NULL || memory->code_page_bits == NULL ||
        page >= memory->page_count) {
        avz_native_fast_memory_commit_write_span(
            fast_path, physical_address, byte_count);
        return;
    }

    const uint8_t code_bits = atomic_load_explicit(
        &memory->code_page_bits[page >> 3], memory_order_relaxed);
    if ((code_bits & (uint8_t)(1u << (page & 7u))) != 0) {
        avz_native_fast_memory_commit_write_span(
            fast_path, physical_address, byte_count);
        return;
    }

    const uint64_t epoch = atomic_load_explicit(
        &memory->current_epoch, memory_order_relaxed);
    const size_t slot = page & (AVZ_FAST_DIRTY_HOT_COUNT - 1u);
    AVZNativeDirtyHotEntry *entry = &fast_path->dirty_hot[slot];
    if (entry->valid && entry->page == page && entry->epoch == epoch)
        return;

    atomic_store_explicit(
        &memory->page_epochs[page], epoch, memory_order_release);
    *entry = (AVZNativeDirtyHotEntry){
        .page = page,
        .epoch = epoch,
        .valid = 1,
    };
}

/* See avz_native_fast_memory_try_read_hot(). Observed RAM can reuse the
 * translation, but still requires the ordinary synchronization and commit. */
#if defined(__clang__) || defined(__GNUC__)
__attribute__((always_inline))
#endif
static inline int avz_native_fast_memory_try_write_hot_impl(
    AVZNativeMemoryFastPath *fast_path,
    uint64_t virtual_address,
    uint8_t width,
    uint64_t value,
    int reject_code,
    int pair,
    uint64_t second
) {
    if (fast_path == NULL || fast_path->ram == NULL ||
        (width != 4 && width != 8 && (pair || (width != 1 && width != 2)))) {
        return 0;
    }

    AVZGuestMemory *memory = fast_path->guest_memory;
    if (memory != NULL) {
        const uint64_t shared_epoch = atomic_load_explicit(
            &memory->translation_epoch, memory_order_relaxed);
        if (shared_epoch != fast_path->observed_shared_translation_epoch)
            return 0;
    }

    const uint64_t page_offset =
        virtual_address & (AVZ_FAST_PAGE_SIZE - 1u);
    const size_t byte_count = pair ? 2u * width : width;

    const uint64_t virtual_page = virtual_address >> AVZ_FAST_PAGE_SHIFT;
    const uint64_t context_tag = avz_fast_translation_context_tag(fast_path, virtual_address);
    const size_t hot_index = (size_t)(
        (virtual_page ^ (context_tag >> AVZ_FAST_PAGE_SHIFT)) &
        (AVZ_FAST_DATA_HOT_COUNT - 1u));
    AVZNativeFastTLBEntry *entry = &fast_path->write_hot[hot_index];
    if (!entry->valid ||
        entry->generation != fast_path->hot_translation_generation ||
        entry->contiguous_span < page_offset + byte_count ||
        entry->virtual_page != virtual_page ||
        entry->context_tag != context_tag || entry->host_page == NULL) {
        return 0;
    }

    size_t page = entry->ram_page_index;
    if (page == UINT32_MAX) {
        if (pair) return 0;
        if (entry->physical_page < fast_path->ram_base) return 0;
        const uint64_t ram_page_offset = entry->physical_page - fast_path->ram_base;
        if (ram_page_offset > fast_path->ram_size ||
            page_offset > fast_path->ram_size - ram_page_offset ||
            byte_count > fast_path->ram_size - ram_page_offset - page_offset) return 0;
        page = (size_t)(ram_page_offset + page_offset) >> AVZ_FAST_PAGE_SHIFT;
    }
    uint8_t observations = 0;
    if (memory != NULL) {
        if (page >= memory->page_count || memory->page_observation_flags == NULL) {
            return 0;
        }
        observations = atomic_load_explicit(
            &memory->page_observation_flags[page], memory_order_acquire);
    }

    /* Stores to executable pages require dispatcher revalidation. */
    if (reject_code && (memory == NULL || memory->code_page_bits == NULL ||
        (atomic_load_explicit(&memory->code_page_bits[page >> 3],
            memory_order_relaxed) & (1u << (page & 7u))) != 0))
        return 0;

    uint8_t *host_address = entry->host_page + page_offset;
    if (observations) {
        return avz_native_fast_write_observed_ram(fast_path, host_address,
            entry->physical_page + page_offset, width, value, pair, second, observations);
    }
    const uintptr_t host_value = (uintptr_t)host_address;
    /* Same-page pair stores validate both elements before either is written.
     * Since the first address is aligned, so is the second. */
    switch (width) {
    case 1:
        __atomic_store_n(host_address, (uint8_t)value, __ATOMIC_RELAXED);
        break;
    case 2:
        if ((host_value & 1u) != 0)
            return 0;
        __atomic_store_n(
            (uint16_t *)host_address, (uint16_t)value, __ATOMIC_RELAXED);
        break;
    case 4:
        if ((host_value & 3u) != 0)
            return 0;
        __atomic_store_n(
            (uint32_t *)host_address, (uint32_t)value, __ATOMIC_RELAXED);
        if (pair)
            __atomic_store_n((uint32_t *)(host_address + 4),
                (uint32_t)second, __ATOMIC_RELAXED);
        break;
    case 8:
        if ((host_value & 7u) != 0)
            return 0;
        __atomic_store_n(
            (uint64_t *)host_address, value, __ATOMIC_RELAXED);
        if (pair)
            __atomic_store_n((uint64_t *)(host_address + 8),
                (uint64_t)second, __ATOMIC_RELAXED);
        break;
    default:
        return 0;
    }

    avz_native_fast_memory_commit_unobserved_write_hot(
        fast_path,
        memory,
        page,
        entry->physical_page + page_offset,
        byte_count
    );
    if (fast_path->detailed_statistics_enabled) {
        fast_path->statistics.write_tlb_hits++;
        fast_path->statistics.write_hits += pair ? 2 : 1;
    }
    return 1;
}

#if defined(__clang__) || defined(__GNUC__)
__attribute__((always_inline))
#endif
static inline int avz_native_fast_memory_try_write_hot(
    AVZNativeMemoryFastPath *fast_path, uint64_t address, uint8_t width,
    uint64_t value
) {
    return avz_native_fast_memory_try_write_hot_impl(
        fast_path, address, width, value, 0, 0, 0);
}

#endif
