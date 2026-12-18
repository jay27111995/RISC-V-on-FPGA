#!/usr/bin/env python3
"""
RISC-V FPGA Test Suite

Runs the same host programs against real hardware (VFIO) or against the
Verilator co-simulation server (tb/sim_server).

Usage:
    ./run_tests.py                     # hardware: all SW tests
    ./run_tests.py --sim               # co-simulation: SW tests + host programs
    ./run_tests.py --sim -v            # verbose
    ./run_tests.py -t ecall_test       # single SW test (repeatable)
    ./run_tests.py --sim --host        # co-sim, only the host programs
    ./run_tests.py --sim --sw          # co-sim, only the SW tests
    ./run_tests.py --skip-build        # skip building
    ./run_tests.py --sim --jobs 8      # run co-sim tests in parallel
    ./run_tests.py --sim --zephyr -j 6 # only the Zephyr test apps
    ./run_tests.py --sim --no-zephyr   # skip them (fast bare-metal loop)

SW tests print ===END=== when finished; the script reads UART output until it
sees that marker.
"""

import argparse
import re
import os
import select
import signal
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parent
PCIE = "0000:b1:00.0"
IOMMU = "12"

# Colors
R = '\033[0;31m'
G = '\033[0;32m'
Y = '\033[0;33m'
N = '\033[0m'

END_MARKER = "===END==="

# SW tests (loaded with elf_loader, output read from the virtual UART)
MMODE = ["ecall_test", "timer_int_test", "wfi_test", "fence_test", "trap_drain_test", "irq_branch_test"]
CSR = ["csr_test", "csr_test2", "csr_hazard_test"]
ATOMIC = ["atomic_test"]
GENERAL = [
    "hello_sum", "sum", "sum2", "factorial", "sort_test", "string_test", "linkedlist_test", "tree_test",
    "uart_test", "hello_short"
]
PLATFORM = ["zephyr_compat_test", "plic_test"]
SW_TESTS = MMODE + CSR + ATOMIC + GENERAL + PLATFORM

# Zephyr test apps (riscv-fpga-zephyr/tests, built with its build_tests.sh).
# ELF: $RISCV_ZEPHYR_BUILD/<name>/zephyr/zephyr.elf, default ../riscv-fpga-zephyr/build.
# Skipped when not built. They simulate tens of ms of real time, so co-sim
# takes minutes per test.
ZEPHYR_TESTS = ["zt_threads", "zt_sync", "zt_ipc", "zt_pipe_poll", "zt_timers", "zt_fatal"]
ZEPHYR_BUILD = Path(os.environ.get("RISCV_ZEPHYR_BUILD", str(ROOT.parent / "riscv-fpga-zephyr" / "build")))
ZEPHYR_SIM_TIMEOUT = int(os.environ.get("RISCV_ZEPHYR_SIM_TIMEOUT", "1200"))

# Interactive SW tests: keyboard input to type (uart_console forwards printable
# characters only, so a space ends a number) and text that must appear.
# Tests with an "expect" pass on that text even without ===END===.
SW_SPEC = {
    "sum": {"input": "10 ", "expect": "Sum(1..10) = 55"},
    "hello_sum": {"input": "3 4 ", "expect": "3 + 4 = 7"},
    "factorial": {"input": "5 ", "expect": "5! = 120"},
    "uart_test": {"input": "xyz", "expect": "Hi!\nxyz"},  # echo loop, never ends
}

# Host programs (self-checking, exit code 0 = pass)
HOST_TESTS = ["riscv_host", "test_sniffer", "test_logger", "test_programs"]

# Per-test wall-clock budget in co-simulation (seconds)
SIM_TIMEOUT = int(os.environ.get("RISCV_SIM_TIMEOUT", "120"))


class Backend:
    """How a test reaches the SoC: real hardware, or a private sim_server."""

    def __init__(self, sim, tag=""):
        self.sim = sim
        self.server = None
        self.addr = "sim" if sim else PCIE
        self.group = "0" if sim else IOMMU
        self.env = dict(os.environ)
        self.env["VFIO_QUIET"] = "1"
        # Simulated cycles per host microsecond. uart_console polls with
        # usleep(), so a low value keeps co-sim runs short; the CPU's own
        # behaviour does not depend on it.
        self.env.setdefault("RISCV_SIM_MHZ", "5")
        if sim:
            self.sock = f"/tmp/riscv_sim_{os.getpid()}_{tag}.sock"
            self.env["RISCV_SIM_SOCK"] = self.sock
        self.sudo = [] if sim else ["sudo"]

    def start(self):
        if not self.sim:
            subprocess.run(["sudo", "killall", "-9", "uart_console"], stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=5)
            subprocess.run(["sudo", "fuser", "-k", "-9", f"/dev/vfio/{IOMMU}"], stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=5)
            time.sleep(0.5)
            return
        self.server = subprocess.Popen([os.environ.get("SIM_SERVER", str(ROOT / "tb/sim_server")), "-s", self.sock],
                                       stdout=subprocess.DEVNULL,
                                       stderr=subprocess.DEVNULL)
        for _ in range(100):
            if os.path.exists(self.sock):
                return
            time.sleep(0.05)
        raise RuntimeError("sim_server did not start")

    def stop(self):
        if self.sim and self.server:
            self.server.send_signal(signal.SIGTERM)
            try:
                self.server.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.server.kill()
            self.server = None
            if os.path.exists(self.sock):
                os.unlink(self.sock)
        elif not self.sim:
            self.start()  # hardware cleanup is the same operation

    def run(self, argv, timeout):
        return subprocess.run(self.sudo + argv, cwd=ROOT, env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True, timeout=timeout)


def read_uart(be, timeout, keys="", expect=None):
    """Run uart_console, type `keys`, collect output until END/expect or timeout."""
    cmd = be.sudo + [str(ROOT / "host/bin/uart_console"), be.addr, be.group]
    proc = subprocess.Popen(cmd,
                            cwd=ROOT,
                            env=be.env,
                            stdin=subprocess.PIPE,
                            stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT,
                            universal_newlines=True)
    if keys:
        proc.stdin.write(keys)
        proc.stdin.flush()
    # Read the raw fd: select() cannot see data already buffered by a
    # TextIOWrapper, which would stall us after the first chunk.
    fd = proc.stdout.fileno()
    data = b""
    done = False
    deadline = time.time() + timeout
    while time.time() < deadline and not done:
        ready, _, _ = select.select([fd], [], [], 0.2)
        if not ready:
            if proc.poll() is not None:
                break
            continue
        chunk = os.read(fd, 4096)
        if not chunk:
            break
        data += chunk
        done = END_MARKER.encode() in data or (expect is not None and expect.encode() in data)
    proc.kill()
    proc.wait()
    return data.decode(errors="replace"), done


def run_sw_test(name, verbose, sim, tag):
    """Run one SW test. Returns (result, lines)  result: True/False/None"""
    zephyr = name in ZEPHYR_TESTS
    elf = ZEPHYR_BUILD / name / "zephyr" / "zephyr.elf" if zephyr else ROOT / f"sw/build/{name}.elf"
    if not elf.exists():
        return None, [f"{Y}SKIP{N} {name} (not built)"]

    be = Backend(sim, tag)
    try:
        be.start()
        res = be.run([str(ROOT / "host/bin/elf_loader"), str(elf), be.addr, be.group, "--no-run"], 60 if sim else 30)
        if res.returncode != 0:
            msg = [f"{R}FAIL{N} {name} (load failed)"]
            if verbose:
                msg.append(f"    {res.stderr.strip()}")
            return False, msg
        spec = SW_SPEC.get(name, {})
        if sim:
            budget = ZEPHYR_SIM_TIMEOUT if zephyr else SIM_TIMEOUT
        else:
            budget = 10 if zephyr else 3
        output, saw_end = read_uart(be, budget, spec.get("input", ""), spec.get("expect"))
    except Exception as e:  # noqa: BLE001
        return False, [f"{R}FAIL{N} {name} ({e})"]
    finally:
        be.stop()

    low = output.lower()
    failed = "fail" in low and "0 failed" not in low and "0 error" not in low
    # A self-reported error count must be zero (also catches a report whose
    # "FAIL" lines were lost in garbled output)
    m = re.search(r"results:\s*(\d+)\s*error", low)
    if m and int(m.group(1)) != 0:
        failed = True
    missing = spec.get("expect") and spec["expect"] not in output
    if failed or missing or (sim and not saw_end):
        why = "" if failed else (f" (missing '{spec['expect']}')" if missing else " (no ===END=== marker)")
        lines = [f"{R}FAIL{N} {name}{why}"]
        res_ok = False
    elif output.strip():
        lines = [f"{G}PASS{N} {name}"]
        res_ok = True
    else:
        return None, [f"{Y}?{N} {name} (no output)"]
    if verbose or not res_ok:
        for line in output.strip().split('\n')[-8:]:
            lines.append(f"    | {line}")
    return res_ok, lines


def run_host_test(name, verbose, sim, tag):
    """Run one self-checking host program (exit code 0 = pass)."""
    exe = ROOT / f"host/bin/{name}"
    if not exe.exists():
        return None, [f"{Y}SKIP{N} {name} (not built)"]
    be = Backend(sim, tag)
    try:
        be.start()
        res = be.run([str(exe), be.addr, be.group], SIM_TIMEOUT if sim else 60)
    except Exception as e:  # noqa: BLE001
        return False, [f"{R}FAIL{N} {name} ({e})"]
    finally:
        be.stop()
    ok = res.returncode == 0 and "FAIL" not in res.stdout.replace("0 FAIL", "")
    lines = [f"{G}PASS{N} {name}" if ok else f"{R}FAIL{N} {name} (exit {res.returncode})"]
    if verbose or not ok:
        for line in (res.stdout + res.stderr).strip().split('\n')[-8:]:
            lines.append(f"    | {line}")
    return ok, lines


def build_all(sim):
    print(f"{Y}[1/3] Building host tools...{N}")
    r = subprocess.run(["bash", "build.sh"], cwd=ROOT / "host", stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=120)
    if r.returncode != 0:
        print(f"{R}FAIL: host build failed{N}\n{r.stderr.decode()}")
        return False
    print(f"{G}OK: host tools built{N}")

    print(f"{Y}[2/3] Building SW...{N}")
    subprocess.run(["bash", "build_all.sh"], cwd=ROOT / "sw", timeout=300, stdout=subprocess.DEVNULL)

    if sim:
        print(f"{Y}      Building sim_server...{N}")
        r = subprocess.run(["bash", "build_sim_server.sh"], cwd=ROOT / "tb", stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True, timeout=900)
        if r.returncode != 0:
            print(f"{R}FAIL: sim_server build failed{N}\n{r.stdout}{r.stderr}")
            return False
        print(f"{G}OK: sim_server built{N}")
    return True


def main():
    ap = argparse.ArgumentParser(description="RISC-V FPGA Test Suite")
    ap.add_argument("-v", "--verbose", action="store_true")
    ap.add_argument("-t", "--test", action="append", help="Run specific SW or host test(s)")
    ap.add_argument("--sim", action="store_true", help="Run against tb/sim_server instead of hardware")
    ap.add_argument("--sw", action="store_true", help="Only SW tests")
    ap.add_argument("--host", action="store_true", help="Only host programs (riscv_host, ...)")
    ap.add_argument("--zephyr", action="store_true", help="Only the Zephyr test apps")
    ap.add_argument("--no-zephyr", action="store_true", help="Skip the Zephyr test apps")
    ap.add_argument("-j", "--jobs", type=int, default=1, help="Parallel tests (co-sim only)")
    ap.add_argument("--skip-build", action="store_true")
    args = ap.parse_args()

    os.chdir(ROOT)

    if not args.skip_build and not build_all(args.sim):
        sys.exit(1)
    elif args.sim and not (ROOT / "tb/sim_server").exists():
        print(f"{R}tb/sim_server missing - run without --skip-build{N}")
        sys.exit(1)

    # Build the work list
    jobs = []  # (kind, name)
    if args.test:
        for t in args.test:
            jobs.append(("host" if t in HOST_TESTS else "sw", t))
    elif args.zephyr:
        jobs += [("sw", t) for t in ZEPHYR_TESTS]
    else:
        if not args.host:
            # Longest-running first so they overlap the short ones under -j
            if not args.no_zephyr:
                jobs += [("sw", t) for t in ZEPHYR_TESTS]
            jobs += [("sw", t) for t in SW_TESTS]
        if args.sim and not args.sw:
            jobs += [("host", t) for t in HOST_TESTS]
        elif args.host:
            jobs += [("host", t) for t in HOST_TESTS]

    print(f"{Y}[3/3] Running {len(jobs)} tests ({'co-simulation' if args.sim else 'hardware'})...{N}\n")

    nworkers = args.jobs if args.sim else 1

    def work(item):
        i, (kind, name) = item
        fn = run_host_test if kind == "host" else run_sw_test
        return fn(name, args.verbose, args.sim, str(i))

    t0 = time.time()
    with ThreadPoolExecutor(max_workers=nworkers) as ex:
        results = list(ex.map(work, enumerate(jobs)))

    passed = failed = skipped = 0
    for res, lines in results:
        print("\n".join(lines))
        if res is True:
            passed += 1
        elif res is False:
            failed += 1
        else:
            skipped += 1

    print()
    print("=" * 40)
    print(f"Results: {G}{passed} passed{N}, {R}{failed} failed{N}, {Y}{skipped} skipped{N}  ({time.time() - t0:.0f}s)")
    if failed == 0 and passed > 0:
        print(f"{G}All tests passed!{N}")
    sys.exit(0 if failed == 0 else 1)


if __name__ == "__main__":
    main()
