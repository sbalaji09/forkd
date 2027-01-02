on AC, 3 rounds, median [range] of the rounds; p50 over all episodes

| Concurrent | Side | Episodes/hour | reset p50 | 4 steps p50 | reward p50 | Peak VM memory |
|---|---|---|---|---|---|---|
| 1 | forkd | 5,033 [4,328-5,066] | 84 ms | 0.21 s | 0.42 s | 1.1 GB |
| 1 | docker | 6,685 [6,674-6,706] | 160 ms | 0.25 s | 0.11 s | 2.5 GB |
| 1 | docker-clean | 5,105 [4,944-5,186] | 181 ms | 0.26 s | 0.26 s | 2.5 GB |
| 4 | forkd | 11,745 [11,324-12,010] | 147 ms | 0.39 s | 0.66 s | 1.8 GB |
| 4 | docker | 16,915 [16,736-17,200] | 332 ms | 0.33 s | 0.15 s | 2.5 GB |
| 4 | docker-clean | 11,206 [9,179-11,401] | 415 ms | 0.35 s | 0.51 s | 2.5 GB |
| 8 | forkd | 11,271 [11,060-11,973] | 177 ms | 0.88 s | 1.32 s | 2.4 GB |
| 8 | docker | 17,223 [16,377-17,560] | 689 ms | 0.64 s | 0.31 s | 2.5 GB |
| 8 | docker-clean | 10,308 [9,736-10,914] | 875 ms | 0.71 s | 1.06 s | 2.5 GB |
| 16 | forkd | 11,094 [10,334-11,265] | 227 ms | 2.24 s | 2.61 s | 2.4 GB |
| 16 | docker | 16,807 [15,942-17,590] | 1577 ms | 1.16 s | 0.62 s | 2.6 GB |
| 16 | docker-clean | 10,632 [10,033-12,262] | 1962 ms | 1.16 s | 2.03 s | 2.7 GB |
