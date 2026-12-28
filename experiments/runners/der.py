#!/usr/bin/env python3
"""DER/JER по RTTM: гипотеза против эталона из CSV Veche-bench.

Приближение DER с дискретизацией по центрам кадров: ошибка = (пропуск + ложная речь +
перепутанный говорящий) / эталонные человеко-секунды, с collar вокруг границ
и опцией подсчёта перекрытий. JER использует отдельное оптимальное сопоставление
по Jaccard. Если после фильтрации нет эталонной речи, DER и JER не определены. Коллар нужен, потому что границы реплик в CSV
заданы сценарием, а не разметкой прослушиванием.

    python3 experiments/runners/der.py --ref rttm/ref.rttm --hyp diar/x.rttm
"""

from __future__ import annotations

import argparse
import json
import sys
from collections import defaultdict


def load_rttm(path: str) -> dict[str, list[tuple[float, float, str]]]:
    out: dict[str, list[tuple[float, float, str]]] = defaultdict(list)
    for line in open(path, encoding="utf-8"):
        fields = line.split()
        if len(fields) < 8 or fields[0] != "SPEAKER":
            continue
        start = float(fields[3])
        out[fields[1]].append((start, start + float(fields[4]), fields[7]))
    return out


def timeline(segments: list[tuple[float, float, str]], step: float) -> list[set[str]]:
    """Sample half-open intervals at frame midpoints."""
    import math
    if step <= 0 or not math.isfinite(step):
        raise ValueError("step must be positive and finite")
    if not segments:
        return []
    frames: list[set[str]] = [set() for _ in range(max(0, math.ceil(max(e for _, e, _ in segments) / step)))]
    for start, stop, speaker in segments:
        if start < 0 or stop < start:
            raise ValueError("invalid RTTM interval")
        first = max(0, math.ceil(start / step - 0.5))
        last = min(len(frames), math.ceil(stop / step - 0.5))
        for index in range(first, last):
            frames[index].add(speaker)
    return frames


def optimal_assignment(weights: list[list[float]]) -> list[int]:
    """Maximum-weight one-to-one assignment, with dummy columns/rows as needed."""
    rows = len(weights)
    cols = len(weights[0]) if rows else 0
    n = max(rows, cols)
    if not n:
        return []
    # Hungarian algorithm for a square minimization matrix.
    cost = [[-(weights[i][j] if i < rows and j < cols else 0.0)
             for j in range(n)] for i in range(n)]
    u = [0.0] * (n + 1)
    v = [0.0] * (n + 1)
    p = [0] * (n + 1)
    way = [0] * (n + 1)
    for i in range(1, n + 1):
        p[0] = i
        j0 = 0
        minimum = [float("inf")] * (n + 1)
        used = [False] * (n + 1)
        while True:
            used[j0] = True
            i0 = p[j0]
            delta = float("inf")
            j1 = 0
            for j in range(1, n + 1):
                if not used[j]:
                    current = cost[i0 - 1][j - 1] - u[i0] - v[j]
                    if current < minimum[j]:
                        minimum[j], way[j] = current, j0
                    if minimum[j] < delta:
                        delta, j1 = minimum[j], j
            for j in range(n + 1):
                if used[j]:
                    u[p[j]] += delta
                    v[j] -= delta
                else:
                    minimum[j] -= delta
            j0 = j1
            if p[j0] == 0:
                break
        while j0:
            j1 = way[j0]
            p[j0] = p[j1]
            j0 = j1
    result = [-1] * rows
    for j in range(1, n + 1):
        if 0 < p[j] <= rows and j <= cols:
            result[p[j] - 1] = j - 1
    return result


def jaccard_error(ref_frames: list[set[str]], hyp_frames: list[set[str]]) -> dict:
    ref_by: dict[str, set[int]] = defaultdict(set)
    hyp_by: dict[str, set[int]] = defaultdict(set)
    for index, (ref_set, hyp_set) in enumerate(zip(ref_frames, hyp_frames)):
        for speaker in ref_set:
            ref_by[speaker].add(index)
        for speaker in hyp_set:
            hyp_by[speaker].add(index)
    refs, hyps = sorted(ref_by), sorted(hyp_by)
    weights = [[len(ref_by[r] & hyp_by[h]) / len(ref_by[r] | hyp_by[h]) for h in hyps] for r in refs]
    assignment = optimal_assignment(weights)
    mean = sum(weights[i][j] for i, j in enumerate(assignment) if j >= 0) / len(refs) if refs else 0.0
    return {"jer": 1.0 - mean if refs else None,
            "mean_jaccard": mean if refs else None, "speakers_scored": len(refs)}


def score(ref: list[tuple[float, float, str]], hyp: list[tuple[float, float, str]],
          step: float, collar: float, ignore_overlap: bool) -> dict:
    if collar < 0:
        raise ValueError("collar must be nonnegative")
    ref_frames, hyp_frames = timeline(ref, step), timeline(hyp, step)
    length = max(len(ref_frames), len(hyp_frames))
    ref_frames += [set() for _ in range(length - len(ref_frames))]
    hyp_frames += [set() for _ in range(length - len(hyp_frames))]
    overlap_frames = sum(len(frame) > 1 for frame in ref_frames)
    # Filter before matching, so excluded regions cannot affect speaker assignment or JER.
    from bisect import bisect_left
    boundaries = sorted(boundary for start, stop, _ in ref for boundary in (start, stop))
    def in_collar(index: int) -> bool:
        if not collar or not boundaries:
            return False
        midpoint = (index + 0.5) * step
        position = bisect_left(boundaries, midpoint)
        return ((position < len(boundaries) and boundaries[position] - midpoint < collar)
                or (position > 0 and midpoint - boundaries[position - 1] < collar))
    retained = [(r, h) for index, (r, h) in enumerate(zip(ref_frames, hyp_frames))
                if not in_collar(index) and not (ignore_overlap and len(r) > 1)]
    refs = sorted({speaker for frame, _ in retained for speaker in frame})
    hyps = sorted({speaker for _, frame in retained for speaker in frame})
    intersections: dict[tuple[str, str], int] = defaultdict(int)
    for rs, hs in retained:
        for r in rs:
            for h in hs:
                intersections[r, h] += 1
    weights = [[intersections[r, h] for h in hyps] for r in refs]
    assignment = optimal_assignment(weights)
    mapping = {refs[i]: hyps[j] for i, j in enumerate(assignment) if j >= 0}
    speech = miss = false_alarm = confusion = 0
    for rs, hs in retained:
        nr, nh = len(rs), len(hs)
        correct = sum(mapping.get(r) in hs for r in rs if r in mapping)
        speech += nr
        miss += max(nr - nh, 0)
        false_alarm += max(nh - nr, 0)
        confusion += min(nr, nh) - correct
    return {
        "ref_speech_s": round(speech * step, 2),
        "miss_s": round(miss * step, 2),
        "false_alarm_s": round(false_alarm * step, 2),
        "confusion_s": round(confusion * step, 2),
        "der": (miss + false_alarm + confusion) / speech if speech else None,
        "collar_s": collar,
        "ignore_overlap": ignore_overlap,
        "speakers_ref": len({s for _, _, s in ref}),
        "speakers_hyp": len({s for _, _, s in hyp}),
        "ref_overlap_s": round(overlap_frames * step, 2),
        **jaccard_error([r for r, _ in retained], [h for _, h in retained]),
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--ref", required=True)
    parser.add_argument("--hyp", required=True)
    parser.add_argument("--step", type=float, default=0.01)
    parser.add_argument("--collar", type=float, default=0.25)
    parser.add_argument("--json", default=None)
    args = parser.parse_args(argv)

    ref = load_rttm(args.ref)
    hyp = load_rttm(args.hyp)
    reports = {}
    for key in sorted(set(ref) | set(hyp)):
        for ignore in (False, True):
            label = "with_overlap" if not ignore else "no_overlap"
            reports[f"{key}/{label}"] = score(ref.get(key, []), hyp.get(key, []),
                                              args.step, args.collar, ignore)
    text = json.dumps(reports, ensure_ascii=False, indent=2)
    if args.json:
        open(args.json, "w", encoding="utf-8").write(text)
    print(text)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
