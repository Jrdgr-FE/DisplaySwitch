"""Summarize power-sample CSV windows, with normalized rates for unequal durations."""
import csv
from pathlib import Path
import statistics
import sys


def summarize(path):
    with Path(path).open() as f:
        rows = [{k: float(value) for k, value in row.items()} for row in csv.DictReader(f)]
    if not rows or any(r['seconds'] <= 0 for r in rows):
        raise ValueError('expected positive-duration samples')

    def total(key):
        return sum(r[key] for r in rows)

    duration = total('seconds')
    return {
        'seconds': duration,
        'cpu_ms': total('cpu_ms'),
        'cpu_ms/min': total('cpu_ms') * 60 / duration,
        'median_cpu_ms/min': statistics.median(r['cpu_ms'] * 60 / r['seconds'] for r in rows),
        'interrupt_wakeups': total('interrupt_wakeups'),
        'interrupt_wakeups/min': total('interrupt_wakeups') * 60 / duration,
        'idle_wakeups': total('idle_wakeups'),
        'energy_mJ': total('energy_nj') / 1e6,
        'mean_mW': total('energy_nj') / duration / 1e6,
        'median_mW': statistics.median(r['energy_nj'] / r['seconds'] / 1e6 for r in rows),
        'instructions/sec': total('instructions') / duration,
        'logical_writes': total('logical_writes'),
        'max_footprint_MiB': max(r['footprint_bytes'] for r in rows) / 2**20,
    }


if __name__ == '__main__':
    if len(sys.argv) != 3:
        sys.exit('usage: python3 Tests/compare-power.py before.csv after.csv')
    old, new = (summarize(path) for path in sys.argv[1:])
    print(f'{"metric":26s} {"before":>13s} {"after":>13s} {"change":>9s}')
    for key, before in old.items():
        after = new[key]
        delta = f'{after / before - 1:+.1%}' if before else '—'
        print(f'{key:26s} {before:13.5f} {after:13.5f} {delta:>9s}')
