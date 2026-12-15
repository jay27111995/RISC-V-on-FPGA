# Testbenches and Co-Simulation

Full reference: [docs/simulation.md](../docs/simulation.md).

```bash
./run_unit_tests.sh          # build + run all 13 Verilator benches
./run_unit_tests.sh tb_dmem  # one bench
./build_sim_server.sh        # co-sim server → ./sim_server
./sim_server -v              # serve /tmp/riscv_sim.sock; host tools use "sim"
```

| File                  | Purpose                                                    |
|-----------------------|------------------------------------------------------------|
| `sim_server.cpp`      | Co-sim server: `axi_core_hw` model behind a UNIX socket    |
| `build_sim_server.sh` | Builds it. `RTL=<dir> OUT=<name>` builds another RTL revision. |
| `run_unit_tests.sh`   | Builds/runs each `tb_*.cpp` in its own `obj_dir_<bench>/`  |
| `tb_*.cpp`            | Unit (module) and SoC-level benches                        |

Generated files (`obj_dir*`, `sim_server*`, `*.log`, `*.vcd`) are git-ignored.
