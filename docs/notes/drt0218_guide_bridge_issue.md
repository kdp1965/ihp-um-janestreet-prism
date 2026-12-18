# DRAFT OpenROAD issue (not filed): DRT-0218 from a Metal1 "bridge" between adjacent-track guides

**Version**: OpenROAD v26.4.post5 (LibreLane 3.1.0rc1 Docker image and the native nix build behave the same).
**Design**: a Tiny Tapeout 8x4 tile on IHP sg13g2 (cmos5l flavour), ~25k cells, 33k nets, RT layers Metal2-Metal4,
via access on Metal1.  Two different global-route plans of the same design each fail on one net:

```
[ERROR DRT-0218] Guide is not connected to design for net _09965_.
[ERROR DRT-0218] Guide is not connected to design for net _03335_.
```

The February 2026 router accepts the same designs.

## Mechanism (GuideProcessor::genGuides)

The guides of the failing net contain two pins in horizontally adjacent gcells (193,30) and (192,31)-ish, each
with its own Metal1 access guide, plus Metal2 boxes on the two adjacent columns 192 and 193.

1. `genGuides_merge` turns the guides into per-track gcell intervals.  The two one-gcell Metal1 access guides on
   row 30 merge into one Metal1 interval [192,193].
2. `addTouchingGuidesBridges` looks at the two parallel Metal2 intervals on tracks 192 and 193: they overlap on
   row 30, so a bridge on a neighbouring layer is needed.  `hasGuideInterval` finds the Metal1 interval
   [192,193] on row 30 and accepts it as the bridge.  No Metal3 bridge is added.
3. `constructAdjList` never creates lateral guide-to-guide edges on layers <= VIA_ACCESS_LAYERNUM, so the Metal1
   interval cannot connect anything: column 193 (with one pin) stays an island from column 192 (with the others).
4. `connectDisconnectedComponents` adds ONE shortest same-layer bridge; the candidates tie at distance 0 and the
   chosen bridge adds nothing new.  Error 218.

A Python port of genGuides over the design's guide file reproduces exactly the two rejected nets (and no others);
excluding Metal1 from the bridge test makes both connected.

## Suggested fix

In `addTouchingGuidesBridges`, do not accept an interval on a via-access-only layer (layer <= VIA_ACCESS_LAYERNUM)
as the bridge between two adjacent tracks; add the bridge on the first routing layer above instead.

## Workaround used

A pre-DRT step that adds, for every pair of adjacent-track overlapping guides on a routing layer with no crossing
guide on a neighbouring routing layer, a one-gcell-wide box on the layer above (270-510 boxes on 33k nets).  With
it the router accepts every net.
