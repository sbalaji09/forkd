| N | jobs | wall s | agents/min | peak VM footprint MB | peak agents on Mac MB | peak total MB | peak swap MB (start) | max pressure | pressure stops | CPU busy mean/p90 | daemon CPU s | agent VM wait p50/max ms | test VM wait p50/max ms | API p50/p99 ms | failures |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| 8 | mcp, tests 5 | 207.3 | 2.32 | 3090 | 2738 | 5698 | 8187 (8187) | 1 | 0 | 0.124/0.2 | 0.1 | 6.3/456.2 | 0.6/2.3 | 204/383 | {'tests_run': 8, 'test_failed': 8} |
| 16 | mcp, tests 5 | 212.7 | 4.51 | 5143 | 5475 | 10378 | 7955 (7955) | 1 | 0 | 0.172/0.2 | 0.2 | 775.8/807.7 | 0.7/1.4 | 215/368 | {'tests_run': 16, 'test_failed': 16} |
| 32 | mcp, tests 5 | 224.1 | 8.57 | 9956 | 10953 | 20806 | 7603 (7603) | 1 | 0 | 0.262/0.8 | 0.3 | 1071.9/1230.5 | 0.7/3.8 | 233/536 | {'tests_run': 32, 'test_failed': 32} |
| 48 | mcp, tests 5 | 233.8 | 12.32 | 13218 | 16304 | 29457 | 11483 (7312) | 2 | 19 | 0.296/0.9 | 0.8 | 3654.3/4436.0 | 0.7/161.9 | 245/1246 | {'tests_run': 48, 'test_failed': 48} |
| 64 | mcp, tests 5 | 245.0 | 15.67 | 19136 | 21739 | 40836 | 20682 (7783) | 4 | 19 | 0.376/0.9 | 0.9 | 5674.4/6327.0 | 0.7/2.1 | 271/840 | {'tests_run': 64, 'test_failed': 64} |
