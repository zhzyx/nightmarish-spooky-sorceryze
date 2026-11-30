"""Check the reverse-Z rectangle reduction against exhaustive full-resolution visibility."""

import json
from itertools import product
from random import Random


def padded_half_extent(size):
    return 1 << (((size + 1) // 2) - 1).bit_length()


def reduce_depth(source, width, height):
    source_width, source_height = len(source[0]), len(source)

    def sample(x, y):
        if source_width == 1:
            x = 0
        if source_height == 1:
            y = 0
        if x >= source_width or y >= source_height:
            return 0
        return source[y][x]

    return [
        [min(sample(2 * x + dx, 2 * y + dy) for dx, dy in product(range(2), repeat=2)) for x in range(width)]
        for y in range(height)
    ]


def query_pyramid(levels, x, y, end_x, end_y):
    for level in levels:
        x, y, end_x, end_y = x // 2, y // 2, end_x // 2, end_y // 2
        if end_x - x <= 1 and end_y - y <= 1:
            return min(level[row][col] for row in range(y, end_y + 1) for col in range(x, end_x + 1))
    raise AssertionError("The root must cover the rectangle")


def verify():
    rng = Random(2341)
    counts = dict(rectangles=0, comparisons=0, rejected=0, conservative_keeps=0)
    for width, height in [(1, 1), (1, 9), (9, 1), (5, 3), (8, 6), (9, 7), (13, 7)]:
        for pattern in ("uniform", "hole", "random"):
            source = [[rng.randrange(9) if pattern == "random" else 6 for _ in range(width)] for _ in range(height)]
            if pattern == "hole":
                source[height // 2][width // 2] = 0
            w, h = padded_half_extent(width), padded_half_extent(height)
            levels = [reduce_depth(source, w, h)]
            while w > 1 or h > 1:
                w, h = max(1, w // 2), max(1, h // 2)
                levels.append(reduce_depth(levels[-1], w, h))
            for x, y in product(range(width), range(height)):
                for end_x, end_y in product(range(x, width), range(y, height)):
                    exact = min(source[row][col] for row in range(y, end_y + 1) for col in range(x, end_x + 1))
                    hierarchical = query_pyramid(levels, x, y, end_x, end_y)
                    counts["rectangles"] += 1
                    for nearest in range(9):
                        counts["comparisons"] += 1
                        if nearest < hierarchical:
                            if nearest >= exact:
                                raise AssertionError((width, height, pattern, x, y, end_x, end_y, nearest))
                            counts["rejected"] += 1
                        elif nearest < exact:
                            counts["conservative_keeps"] += 1
    return counts


if __name__ == "__main__":
    print(json.dumps(verify(), indent=2))
