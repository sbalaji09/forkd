on AC, 3 rounds, median [range] of the rounds; p50 over all episodes

| Concurrent | Side | Episodes/hour | reset p50 | 4 steps p50 | reward p50 | Peak VM memory |
|---|---|---|---|---|---|---|
| 1 | forkd | 5,102 [4,894-5,187] | 79 ms | 0.20 s | 0.41 s | 0.9 GB |
| 1 | docker | 6,329 [6,272-6,515] | 166 ms | 0.27 s | 0.12 s | 2.7 GB |
| 1 | docker-clean | 4,954 [4,912-4,990] | 181 ms | 0.27 s | 0.27 s | 2.7 GB |
| 4 | forkd | 12,315 [11,757-12,358] | 143 ms | 0.37 s | 0.63 s | 2.0 GB |
| 4 | docker | 17,391 [17,343-17,619] | 324 ms | 0.32 s | 0.15 s | 2.7 GB |
| 4 | docker-clean | 11,357 [11,243-11,593] | 402 ms | 0.33 s | 0.48 s | 2.7 GB |
| 8 | forkd | 12,840 [11,382-13,523] | 178 ms | 0.80 s | 1.15 s | 2.4 GB |
| 8 | docker | 20,138 [19,678-20,330] | 593 ms | 0.55 s | 0.26 s | 2.7 GB |
| 8 | docker-clean | 12,276 [12,253-12,570] | 765 ms | 0.60 s | 0.90 s | 2.7 GB |
| 16 | forkd | 11,737 [10,845-12,200] | 221 ms | 2.08 s | 2.45 s | 1.6 GB |
| 16 | docker | 18,446 [17,634-18,990] | 1436 ms | 1.05 s | 0.57 s | 2.8 GB |
| 16 | docker-clean | 11,690 [11,420-12,398] | 1779 ms | 0.98 s | 1.89 s | 2.8 GB |
