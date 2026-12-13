# Mapper VR Suppression and Store Identity Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make shared-ID VR learning conservative, per-character, and non-destructive while hardening native row identity and the six review nits.

**Architecture:** `mapper.lua` will obtain a normalized character key from the autologin username, load a character-scoped learned-ID set, and rebuild the working view whenever that key changes. Learned IDs suppress working-map and overlay/pathing state without deleting native or legacy data; only authoritative `no_explorer` frames and an explicit confirmed purge may delete mapper-owned data. Native writes will validate the cached row's external identity before ownership or exit diffs.

**Tech Stack:** Lua 5.1/LuaJIT, Lera plugin APIs, native-map fake, shell test runner, real native-module harness.

---

### Task 1: Character identity and scoped persistence

**Files:**
- Modify: `generic/autologin.lua`
- Modify: `3scapes/mapper.lua`
- Test: `tests/mapper_store_vr_test.lua`

- [ ] Add failing tests for independent learned sets for two autologin usernames, live character switching, the exact fallback key `unknown-character`, its one-time `/map vr` hint, and migration from the old profile-wide native and legacy keys.
- [ ] Run `LERA_ROOT=/var/tmp/mapper-plugin-1211/lera-main luajit tests/mapper_store_vr_test.lua` and confirm the new cases fail for profile-wide persistence.
- [ ] Add `autologin.username()`, centralize `current_character_key()` in mapper, safely encode the metadata suffix, migrate the old key once, and reload/suppress the correct working set when identity changes. The user-facing identity is the normalized autologin username; manual logins remain under the literal `unknown-character` key and `/map vr` prints the fallback hint at most once per mapper load.
- [ ] Re-run the focused test and confirm the character-scoping cases pass.

### Task 2: Conservative, suppression-only shared-ID learning

**Files:**
- Modify: `3scapes/mapper.lua`
- Test: `tests/mapper_store_vr_test.lua`

- [ ] Replace deletion expectations with failing regressions proving learning preserves the owned row and inbound exits, one in-place rename with `{n=460,e=0}` never learns, and two consecutive qualifying move frames with every listed exit resolving to self do learn.
- [ ] Run the focused test and confirm the regressions fail for the current one-frame/zero-tolerant/deleting behavior.
- [ ] Require every listed exit to resolve to self, track two consecutive changed move observations, suppress learned IDs only from working state, and restore intact data on forget. In legacy mode, maintain a canonical all-rooms representation separate from the character-filtered working map so serialization retains suppressed targets and inbound edges.
- [ ] Add and test `/map vr purge <id> confirm`, keeping learned suppression while deleting only mapper-owned target/inbound data; keep `no_explorer` authoritative and non-persistent.
- [ ] Re-run the focused test and confirm the learning, forget, purge, and authoritative cleanup cases pass.

### Task 3: Live row identity and ownership index hardening

**Files:**
- Modify: `tests/support/fake_map.lua`
- Modify: `3scapes/mapper.lua`
- Test: `tests/mapper_store_vr_test.lua`

- [ ] Add an opt-in SQLite-style top-row ID reuse mode to the fake map and failing tests for foreign-row reuse and different-owned-row reuse.
- [ ] Run the focused test and confirm mapper trusts the reused row incorrectly.
- [ ] On external-ID mismatch, clear both sides of the stale cache, re-resolve once, and live-read the resolved row before any ownership or exit diff.
- [ ] Add a failing assertion that live ownership loss removes the external ID from persisted ownership metadata, then persist that index update atomically.
- [ ] Re-run the focused test and confirm reused rows stay untouched while the revisited room is recreated with complete exits.

### Task 4: Remaining store and legacy correctness nits

**Files:**
- Modify: `3scapes/mapper.lua`
- Test: `tests/mapper_store_vr_test.lua`

- [ ] Add failing tests that an empty `no_explorer` cleanup does not bump `store_version`, successful legacy learning preserves the serialized target and inbound edges, legacy forget restores that intact graph, legacy suppression restores working state if save fails, and flags `2^31 | 1` preserve their high part when the virtual bit changes.
- [ ] Run the focused test and confirm each regression fails for the current behavior.
- [ ] Advance the version only when authoritative cleanup finds a target, make legacy suppression remove-before-save against the canonical all-rooms representation with rollback, and replace 32-bit bit operations with arithmetic low-flag preservation.
- [ ] Re-run the focused test and confirm all nit regressions pass.

### Task 5: Documentation and help accuracy

**Files:**
- Modify: `README.md`
- Modify: `3scapes/mapper.lua`
- Test: `tests/mapper_store_vr_test.lua`

- [ ] Update `/map vr` output/help and README to describe name/ID-change move observations, the two-frame all-self fallback, same-name/identical-snapshot blind spots, per-character keys, the autologin-username identity source and manual-login `unknown-character` limitation, suppression/forget/purge semantics, and authoritative per-frame `no_explorer` support expected soon.
- [ ] Add focused command-output assertions for fallback wording and purge confirmation syntax.
- [ ] Run the focused test.

### Task 6: Full verification

**Files:**
- Verify all modified files and repository state.

- [ ] Run `git diff --check` in `plugins`.
- [ ] Run `LERA_ROOT=/var/tmp/mapper-plugin-1211/lera-main ./run_tests.sh` in `plugins`.
- [ ] Rebuild and run `/var/tmp/mapper-plugin-1211/harness` against `/var/tmp/mapper-plugin-1211/lera-main` with a fresh profile, following its local instructions.
- [ ] Inspect `git status --short` and the final diff; do not commit, push, create a branch, or access the network.
