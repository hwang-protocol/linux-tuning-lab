// hog：申请 N MB 内存并逐页写入，每写 100MB 打印一次，写完后一直占着。
// 用法：hog <MB> [每100MB之间暂停的毫秒数]
// 编译：gcc -O2 -static -o hog hog.c
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv) {
  long mb = argc > 1 ? atol(argv[1]) : 100;
  long pause_ms = argc > 2 ? atol(argv[2]) : 0;
  for (long i = 0; i < mb; i++) {
    char *p = malloc(1 << 20);
    if (!p) { printf("malloc failed at %ld MB\n", i); fflush(stdout); break; }
    memset(p, 1, 1 << 20);
    if ((i + 1) % 100 == 0) {
      printf("allocated %ld MB\n", i + 1); fflush(stdout);
      if (pause_ms) usleep(pause_ms * 1000);
    }
  }
  printf("holding\n"); fflush(stdout);
  for (;;) pause();
}
