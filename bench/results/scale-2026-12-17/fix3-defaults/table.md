| N | jobs | wall s | agents/min | peak VM footprint MB | peak swap MB (start) | max pressure | pressure stops | CPU busy mean/p90 | daemon CPU s | agent VM wait p50/max ms | test VM wait p50/max ms | API p50/p99 ms | failures |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| 8 | default | 208.8 | 2.3 | 5769 | 6817 (6817) | 1 | 0 | 0.157/0.2 | 0.7 | 468.5/556.4 | 0.6/2.0 | 303/413 | {'tests_run': 8, 'test_failed': 8} |
| 16 | default | 214.7 | 4.47 | 10876 | 6625 (6625) | 1 | 0 | 0.181/0.2 | 1.5 | 856.2/1190.8 | 0.6/2.8 | 286/476 | {'tests_run': 16, 'test_failed': 16} |
| 32 | default | 412.2 | 4.66 | 17478 | 6465 (6465) | 1 | 0 | 0.197/0.3 | 3.2 | 1181.1/1681.8 | 0.7/433.8 | 321/595 | {'tests_run': 32, 'test_failed': 32} |
| 48 | default | 424.1 | 6.79 | 17873 | 5863 (5863) | 1 | 0 | 0.215/0.4 | 4.7 | 512.3/1714.8 | 0.7/538.7 | 295/538 | {'tests_run': 48, 'test_failed': 48} |
| 64 | default | 622.5 | 6.17 | 17164 | 5735 (5735) | 1 | 0 | 0.215/0.3 | 6.4 | 46.4/1814.3 | 0.7/462.4 | 304/609 | {'tests_run': 64, 'test_failed': 64} |
