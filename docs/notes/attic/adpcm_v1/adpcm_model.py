# IMA ADPCM reference model for the PRISM ADPCM chroma (chroma_adpcm):
# the step table, the index table, a bit-exact decoder (the IMA / DVI
# algorithm as in the Microsoft / Apple IMA codecs, truncating shifts,
# predictor clamped to 16 bits, index clamped to 0..88) and a matching
# encoder, plus the test signals.

import math

STEP_TABLE = [
        7,     8,     9,    10,    11,    12,    13,    14,    16,    17,
       19,    21,    23,    25,    28,    31,    34,    37,    41,    45,
       50,    55,    60,    66,    73,    80,    88,    97,   107,   118,
      130,   143,   157,   173,   190,   209,   230,   253,   279,   307,
      337,   371,   408,   449,   494,   544,   598,   658,   724,   796,
      876,   963,  1060,  1166,  1282,  1411,  1552,  1707,  1878,  2066,
     2272,  2499,  2749,  3024,  3327,  3660,  4026,  4428,  4871,  5358,
     5894,  6484,  7132,  7845,  8630,  9493, 10442, 11487, 12635, 13899,
    15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767]

INDEX_TABLE = [-1, -1, -1, -1, 2, 4, 6, 8]


def clamp(v, lo, hi):
    return lo if v < lo else hi if v > hi else v


def diff_of(step, nibble):
    ''' The magnitude the nibble adds: four truncating terms '''
    d = step >> 3
    if nibble & 4: d += step
    if nibble & 2: d += step >> 1
    if nibble & 1: d += step >> 2
    return d


class ImaState:
    def __init__(self, predictor=0, index=0):
        self.predictor = predictor
        self.index = index

    def decode(self, nibble):
        ''' One nibble -> the new predictor (the PCM sample); updates the state '''
        step = STEP_TABLE[self.index]
        d = diff_of(step, nibble)
        if nibble & 8:
            self.predictor = clamp(self.predictor - d, -32768, 32767)
        else:
            self.predictor = clamp(self.predictor + d, -32768, 32767)
        self.index = clamp(self.index + INDEX_TABLE[nibble & 7], 0, 88)
        return self.predictor

    def encode(self, sample):
        ''' One PCM sample -> the nibble (reference encoder, then decode to track) '''
        step = STEP_TABLE[self.index]
        delta = sample - self.predictor
        nibble = 0
        if delta < 0:
            nibble = 8
            delta = -delta
        if delta >= step:
            nibble |= 4
            delta -= step
        if delta >= step >> 1:
            nibble |= 2
            delta -= step >> 1
        if delta >= step >> 2:
            nibble |= 1
        self.decode(nibble)
        return nibble


def encode(samples):
    st = ImaState()
    return [st.encode(s) for s in samples]


def decode(nibbles):
    ''' Per nibble: (step used, pcm out, index after) '''
    st = ImaState()
    out = []
    for n in nibbles:
        step = STEP_TABLE[st.index]
        pcm = st.decode(n)
        out.append((step, pcm, st.index))
    return out


def sine(n, amplitude, freq, fs=8000, phase=0.0):
    return [int(round(amplitude * math.sin(2 * math.pi * freq * k / fs + phase))) for k in range(n)]


def square(n, amplitude, period):
    return [amplitude if (k // (period // 2)) % 2 == 0 else -amplitude for k in range(n)]
