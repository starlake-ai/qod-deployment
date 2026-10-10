load helpers
setup() { setup_common; . "$BM/lib/sizing.sh"; }
teardown() { teardown_common; }

@test "Advance-1 class: 64 GiB / 16 cpus" {
  run compute_sizing 64 16
  [ "$output" = "NODES=3 THREADS=4 MEMORY_LIMIT_GIB=12" ]
}

@test "128 GiB / 32 cpus" {
  run compute_sizing 128 32
  [ "$output" = "NODES=7 THREADS=4 MEMORY_LIMIT_GIB=12" ]
}

@test "cpu bound host" {
  run compute_sizing 256 10
  [ "$output" = "NODES=2 THREADS=4 MEMORY_LIMIT_GIB=12" ]
}

@test "large host capped at 8 nodes" {
  run compute_sizing 512 64
  [ "$output" = "NODES=8 THREADS=4 MEMORY_LIMIT_GIB=12" ]
}

@test "small host shrinks the node" {
  run compute_sizing 16 4
  [ "$output" = "NODES=1 THREADS=2 MEMORY_LIMIT_GIB=6" ]
}

@test "custom node size" {
  run compute_sizing 256 64 32
  [ "$output" = "NODES=7 THREADS=8 MEMORY_LIMIT_GIB=25" ]
}

@test "too small host fails" {
  run compute_sizing 8 2
  [ "$status" -eq 1 ]
}
