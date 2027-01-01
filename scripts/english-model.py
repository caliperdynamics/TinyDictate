"""Extract the English rows from the pinned TinyASR en-ru-uk TZF3 pack.

Mirror the TZF3 reader in tinyasr/src/model.rs. English is the first block,
so shared and English token IDs, quantized codes and scales stay unchanged.
Reject a different layout until the upstream change has been reviewed.
"""
import gzip
import io
import math
from pathlib import Path
import struct
import sys


def require(valid):
    if not valid:
        raise ValueError("Unexpected TinyASR layout. Review the English model export.")


def extract(source):
    src = io.BytesIO(source)
    dst = io.BytesIO()

    def read(n):
        data = src.read(n)
        require(len(data) == n)
        return data

    def number(size=4):
        return int.from_bytes(read(size), 'little')

    def write(n, size=4):
        dst.write(n.to_bytes(size, 'little'))

    def string():
        return read(number(2)).decode()

    def put(value):
        data = value.encode()
        write(len(data), 2)
        dst.write(data)

    def rows(total, keep, width):
        read(-src.tell() % 4)
        dst.write(bytes(-dst.tell() % 4))
        dst.write(read(total * width)[:keep * width])

    require(read(4) == b'TZF3')
    dst.write(b'TZF3')
    cfg = {string(): number() for _ in range(number())}
    text = {string(): string() for _ in range(number())}
    require([text[f'lang.{i}'] for i in range(3)] == ['en', 'ru', 'uk'])
    require(cfg['n_langs'] == 3 and cfg['shared'] == 32 and cfg['lang_size'] == 1024)
    vocab = cfg['vocab']
    require(vocab == 3104)
    kept = cfg['shared'] + cfg['lang_size']
    cfg.update(n_langs=1, vocab=kept)
    write(len(cfg))
    for key, value in cfg.items():
        put(key)
        write(value)
    require(set(text) == {'lang.0', 'lang.1', 'lang.2', 'lang.2.own'})
    write(1)
    put('lang.0')
    put('en')

    trims = {
        'decoder.embedding.weight': (vocab, kept),
        'joiner.output_linear.bias': (vocab, kept),
        'joiner.output_linear.weight': (vocab, kept),
        'lang_embed.weight': (16, 1),
    }
    tensors = number()
    write(tensors)
    for _ in range(tensors):
        name = string()
        quantized = number(1)
        dims = [number() for _ in range(number(1))]
        require(quantized in (0, 1))
        total = dims[0] if dims else 1
        keep = total
        if name in trims:
            expected, keep = trims.pop(name)
            require(total == expected)
            dims[0] = keep
        else:
            require(vocab not in dims)
        put(name)
        write(quantized, 1)
        write(len(dims), 1)
        for dim in dims:
            write(dim)
        width = math.prod(dims[1:])
        if quantized:
            header = read(6)
            dst.write(header)
            bits, group, scale = struct.unpack('<BIB', header)
            require(bits in (4, 8) and group > 0)
            groups = (width + group - 1) // group
            require(groups * group * bits % 8 == 0)
            rows(total, keep, groups * group * bits // 8)
            rows(total, keep, groups * (2 if scale == 1 else 4))
        else:
            rows(total, keep, width * 4)
    require(not trims and number() == vocab)
    write(kept)
    for i in range(vocab):
        token = string()
        if i < kept:
            require(not set(text['lang.2.own']).intersection(token))
            put(token)
    require(not src.read(1))
    return dst.getvalue()


if __name__ == '__main__':
    with gzip.open(sys.argv[1], 'rb') as archive:
        Path(sys.argv[2]).write_bytes(extract(archive.read()))
