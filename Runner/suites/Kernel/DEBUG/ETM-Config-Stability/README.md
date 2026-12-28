# ETM-Config-Stability

Debug build validation. Repeats addr_idx cycling, reset and invalid-write rejection on every CPU trace source for ITERATIONS (default 200), checking fds, processes, SUnreclaim growth (MAX_SLAB_GROWTH_KB), MemAvailable drop (larger of MAX_MEM_DROP_KB and MAX_MEM_DROP_PCT percent of MemTotal, default 1) and kernel log. SKIP when no CoreSight CPU source exists.
