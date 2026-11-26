// spin：单线程浮点计算吞吐，用来看同一物理核上的超线程兄弟是否互相拖慢。
// 用法：spin <秒数>    输出：每秒完成多少百万次乘加（Mops/s），以及运行在哪个 CPU 上
// 编译：gcc -O2 -static -o spin spin.c
#define _GNU_SOURCE
#include <sched.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec / 1e9; }

int main(int argc, char **argv) {
  double secs = argc > 1 ? atof(argv[1]) : 10;
  volatile double sink;
  double a[8] = {1, 1, 1, 1, 1, 1, 1, 1};
  long long ops = 0; double t0 = now(), t;
  do {
    for (int i = 0; i < 1000000; i++)
      for (int j = 0; j < 8; j++) a[j] = a[j] * 1.0000001 + 0.0000001;
    ops += 8000000; t = now();
  } while (t - t0 < secs);
  sink = a[0] + a[7]; (void)sink;
  printf("cpu=%d  %.0f Mops/s\n", sched_getcpu(), ops / (t - t0) / 1e6);
  return 0;
}
