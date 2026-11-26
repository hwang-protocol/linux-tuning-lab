// 只申请不使用：看 overcommit 策略是否放行
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
int main(int c,char**v){ size_t gb=atol(v[1]);
  void*p=mmap(NULL,gb<<30,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_ANONYMOUS,-1,0);
  printf("mmap %zuG: %s\n",gb,p==MAP_FAILED?"FAILED (Cannot allocate memory)":"OK"); return 0; }
