#!/usr/bin/env python3
"""Offline R4 World-Anchored checks for N1 block-space spread, N3 slots, and N2 billboard.

The geometry assumptions match CalenorWLGeometry.m's audit fixture:
fx=1.2, fy=1.8, distance=5 blocks, jitter +/-0.30 block at range=1.
"""

import math
import random
from collections import Counter

SAMPLES = 15000
SEED = 20261202
FX = 1.2
FY = 1.8
DISTANCE = 5.0
HEAT_NDC = 0.30
JITTER_BLOCK = 0.30

SLOTS = [
    (-6.0,  4.0),  # 0 left-up
    ( 6.0,  4.0),  # 1 right-up
    (-6.0,  0.0),  # 2 left-middle
    ( 6.0,  0.0),  # 3 right-middle
    ( 0.0,  4.0),  # 4 center-up
    (-6.0, -4.0),  # 5 left-down
    ( 6.0, -4.0),  # 6 right-down
]
MAX_BLOCK_X = 6.0
MAX_RANDOM_Y = 4.0
MAX_MANUAL_Y = 6.0
MAX_TOTAL_Y = 8.0
ORDER = [0, 1, 2, 3, 4, 6, 5]
MIRROR = [1, 0, 3, 2, 4, 6, 5]
LEFT = {0, 2, 5}
RIGHT = {1, 3, 6}


def slot_side(slot: int) -> int:
    return -1 if slot in LEFT else 1 if slot in RIGHT else 0


def block_offset(slot: int, sample: int, range_value: float, manual_y: float = 0.0):
    block_x, block_y = SLOTS[slot]
    min_x_block = HEAT_NDC * DISTANCE / FX
    jitter_x = 2.0 * ((sample & 0xFFFF) / 65535.0 - 0.5)
    jitter_y = 2.0 * ((sample >> 16) / 65535.0 - 0.5)
    jitter_x_block = JITTER_BLOCK * range_value * jitter_x
    jitter_y_block = JITTER_BLOCK * range_value * jitter_y

    if block_x == 0:
        local_x = jitter_x_block
    else:
        sign = -1.0 if block_x < 0 else 1.0
        abs_x = abs(block_x)
        local_x = sign * (min_x_block + range_value * (abs_x - min_x_block)) + jitter_x_block
    random_y = max(-MAX_RANDOM_Y, min(MAX_RANDOM_Y, range_value * block_y + jitter_y_block))
    manual_y = max(-MAX_MANUAL_Y, min(MAX_MANUAL_Y, manual_y))
    local_x = max(-MAX_BLOCK_X, min(MAX_BLOCK_X, local_x))
    local_y = max(-MAX_TOTAL_Y, min(MAX_TOTAL_Y, random_y + manual_y))
    center_x = local_x * FX / DISTANCE
    center_y = local_y * FY / DISTANCE
    return local_x, local_y, center_x, center_y


def select_slot(sequence: int, last_side: int, side_run: int):
    slot = ORDER[sequence % len(ORDER)]
    side = slot_side(slot)
    if side_run >= 2 and side != 0 and side == last_side:
        slot = MIRROR[slot]
        side = -side
    return slot, side


def main() -> None:
    rng = random.Random(SEED)
    counts = Counter()
    heat_hits = 0
    adjacent_same_slot = 0
    last_slot = -1
    last_side = 0
    side_run = 0
    max_side_run = 0
    min_side_x = math.inf
    max_abs_x = 0.0
    max_abs_y = 0.0
    max_manual_total_y = 0.0
    range_extrema = {0.0: (math.inf, 0.0), 0.5: (math.inf, 0.0), 1.0: (math.inf, 0.0)}

    for n in range(SAMPLES):
        slot, side = select_slot(n, last_side, side_run)
        sample = rng.getrandbits(32)
        local_x, local_y, center_x, center_y = block_offset(slot, sample, 1.0)
        max_abs_x = max(max_abs_x, abs(local_x))
        counts[slot] += 1
        if last_slot == slot:
            adjacent_same_slot += 1
        last_slot = slot
        if side == 0:
            side_run = 0
            last_side = 0
        else:
            side_run = side_run + 1 if side == last_side else 1
            last_side = side
        max_side_run = max(max_side_run, side_run)
        if side != 0:
            min_side_x = min(min_side_x, abs(block_offset(slot, sample, 1.0)[0]))
        max_abs_y = max(max_abs_y, abs(local_y))
        for manual_y in (-MAX_MANUAL_Y, MAX_MANUAL_Y):
            _, total_y, _, _ = block_offset(slot, sample, 1.0, manual_y)
            max_manual_total_y = max(max_manual_total_y, abs(total_y))
        if abs(center_x) < HEAT_NDC and abs(center_y) < HEAT_NDC:
            heat_hits += 1

        for range_value in range_extrema:
            side_x, y, _, _ = block_offset(slot, sample, range_value)
            old_x, old_y = range_extrema[range_value]
            if side != 0:
                old_x = min(old_x, abs(side_x))
            range_extrema[range_value] = (old_x, max(old_y, abs(y)))

    mean_count = SAMPLES / len(SLOTS)
    min_count, max_count = min(counts.values()), max(counts.values())
    variation = (max_count - min_count) / mean_count * 100.0

    print(f"N={SAMPLES}, slots={len(SLOTS)}, mean_count={mean_count:.3f}")
    print(f"min_count={min_count}, max_count={max_count}")
    print(f"slot_count_variation={variation:.3f}%")
    print(f"heat_hits={heat_hits}")
    print(f"adjacent_same_slot={adjacent_same_slot}")
    print(f"max_side_run={max_side_run}")
    print(f"range1 min_abs_side_horizontal_block={min_side_x:.3f}")
    print(f"range1 max_abs_horizontal_block={max_abs_x:.3f} (limit={MAX_BLOCK_X:.1f})")
    print(f"range1 max_abs_vertical_block={max_abs_y:.3f} (random limit={MAX_RANDOM_Y:.1f})")
    print(f"manual+random max_abs_total_vertical_block={max_manual_total_y:.3f} (total limit={MAX_TOTAL_Y:.1f})")
    for range_value, (min_x, max_y) in sorted(range_extrema.items()):
        print(f"range={range_value:.2f} min_abs_horizontal_block={min_x:.3f} max_abs_vertical_block={max_y:.3f}")

    # Billboard: at each yaw, plane right/down match camera right/up; normal is camera back.
    # The vector from plane to camera is local +Z, so the backface dot is the 5-block distance.
    for degrees in (0, 90, 180, 270):
        angle = math.radians(degrees)
        back = (math.sin(angle), -math.cos(angle), 0.0)
        to_camera = tuple(axis * DISTANCE for axis in back)
        dot = sum(normal_axis * vector_axis for normal_axis, vector_axis in zip(back, to_camera))
        print(f"billboard_normal_dot_toward_camera={dot:.3f} for {degrees} degrees")


if __name__ == "__main__":
    main()
