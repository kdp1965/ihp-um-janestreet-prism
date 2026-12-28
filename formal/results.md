# Formal suite results (2026-12-27 21:27)

| job | mode | depth | result | time | notes |
|---|---|---|---|---|---|
| p1_fifo_bounds | bmc | 40 | PASS | 11 s | P1 flop FIFO: occupancy / flags contract |
| p1_fifo_bounds | prove | 20 | PROVEN | 4 s | P1 flop FIFO: occupancy / flags contract |
| p1_fifo_bounds | cover | 60 | all reached | 18 s | P1 flop FIFO: occupancy / flags contract; 4 reached |
| p2_fifo_order | bmc | 30 | PASS | 91 s | P2 flop FIFO: n-th byte in = n-th byte out |
| p2_fifo_order | prove | 10 | BOUNDED (induction open) | 1 s | P2 flop FIFO: n-th byte in = n-th byte out |
| p2_fifo_order | cover | 24 | all reached | 1 s | P2 flop FIFO: n-th byte in = n-th byte out; 1 reached |
| p3_crc_counter | bmc | 40 | PASS | 13 s | P3 CRC unit counter mode: compare + step table |
| p3_crc_counter | prove | 10 | PROVEN | 2 s | P3 CRC unit counter mode: compare + step table |
| p3_crc_counter | cover | 40 | all reached | 0 s | P3 CRC unit counter mode: compare + step table; 4 reached |
| p4_prism_halt | bmc | 30 | PASS | 586 s | P4 core: a halted shard's SI and outputs freeze |
| p4_prism_halt | prove | 12 | BOUNDED (induction open) | 12 s | P4 core: a halted shard's SI and outputs freeze |
| p4_prism_halt | cover | 30 | all reached | 1 s | P4 core: a halted shard's SI and outputs freeze; 4 reached |
| p5_prism_fracture | bmc | 30 | PASS | 545 s | P5 core: fracture isolation, bank-B addressing |
| p5_prism_fracture | prove | 12 | BOUNDED (induction open) | 14 s | P5 core: fracture isolation, bank-B addressing |
| p5_prism_fracture | cover | 30 | all reached | 1 s | P5 core: fracture isolation, bank-B addressing; 3 reached |
| p6_sram_fifo | bmc | 24 | PASS | 1100 s | P6 SRAM FIFO: byte integrity across words, count, gap |
| p6_sram_fifo | prove | 10 | BOUNDED (induction open) | 6 s | P6 SRAM FIFO: byte integrity across words, count, gap |
| p6_sram_fifo | cover | 28 | all reached | 8 s | P6 SRAM FIFO: byte integrity across words, count, gap; 4 reached |
| m1_fifo_row_off_by_one | bmc | 40 | FAIL as required | 0 s | P2 on prism_fifo with the row decode off by one; trace in m1_fifo_row_off_by_one/engine_0/ |
| m2_fifo_full_never | bmc | 40 | FAIL as required | 6 s | P1 on prism_fifo whose `full` never asserts; trace in m2_fifo_full_never/engine_0/ |
| m3_crc_compare_gt | bmc | 40 | FAIL as required | 0 s | P3 on prism_crc comparing > instead of >=; trace in m3_crc_compare_gt/engine_0/ |
| m4_prism_halt_dropped | bmc | 30 | FAIL as required | 2 s | P4 on prism.v with the halt hold on next_si dropped; trace in m4_prism_halt_dropped/engine_0/ |
| m5_sram_fifo_lane3_lost | bmc | 24 | FAIL as required | 1 s | P6 on prism_sram_fifo writing 0 for the fourth lane; trace in m5_sram_fifo_lane3_lost/engine_0/ |
| p4x_halt_outputs_finding | bmc | 30 | FAIL as required | 1 s | P4.b unqualified: entry breakpoint on the halted state; trace in p4x_halt_outputs_finding/engine_0/ |

SUITE: OK
