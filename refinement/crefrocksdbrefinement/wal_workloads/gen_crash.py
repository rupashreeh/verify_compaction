# Writes one random crash workload for check_wal_mem: options, then 6 to 25
# lines of put, batch, flush and syncwal over column families a and b, with
# crashes, ending in a crash. Torn writes are on.  python3 gen_crash.py <seed>
import random, sys
r = random.Random(int(sys.argv[1]))
print("set sync %d" % (r.random() < 0.3))
print("set avoid_flush_recovery %d" % r.randint(0, 1))
print("set atomic_flush %d" % r.randint(0, 1))
print("set recovery %s" % r.choice(["pit", "tolerate"]))
print("set max_total_wal_kb %d" % r.choice([0, 0, 128]))
print("set torn 1\nset seed %s" % sys.argv[1])
k = 0
for _ in range(r.randint(6, 25)):
    c, cf, n = r.random(), r.choice("ab"), r.randint(1, 300)
    if c < 0.45: print("put %s %d %d" % (cf, k, k + n)); k += n
    elif c < 0.6: print("batch %s %d %d" % (cf, k, k + n)); k += n
    elif c < 0.75: print("flush %s" % cf)
    elif c < 0.82: print("syncwal")
    else: print("crash")
print("crash")
