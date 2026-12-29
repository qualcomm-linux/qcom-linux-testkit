# ETM-Config-Concurrency

Debug build validation. One writer and one reader per CPU trace source run together (ROUNDS, default 100) under 2 busy-loop CPU loads (LOAD=0 disables); each writer checks its own addr_idx and masked s_exlevel values are undisturbed. SKIP when no CoreSight CPU source exists.
