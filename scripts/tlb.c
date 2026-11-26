// 随机访问一大块内存，测 TLB 的影响
// 用法: tlb <MB> <mode> ;  mode 0=普通 mmap  1=madvise(MADV_HUGEPAGE)  2=MAP_HUGETLB
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
static double now(void){struct timespec t;clock_gettime(CLOCK_MONOTONIC,&t);return t.tv_sec+t.tv_nsec/1e9;}
int main(int c,char**v){
  size_t mb=atol(v[1]); int mode=atoi(v[2]); size_t n=mb<<20;
  int fl=MAP_PRIVATE|MAP_ANONYMOUS|(mode==2?MAP_HUGETLB:0);
  double t0=now();
  uint64_t*p=mmap(NULL,n,PROT_READ|PROT_WRITE,fl,-1,0);
  if(p==MAP_FAILED){perror("mmap");return 1;}
  if(mode==1) madvise(p,n,MADV_HUGEPAGE);
  memset(p,1,n);                       // 第一次写：触发缺页
  double t1=now();
  size_t cnt=n/8, x=12345; uint64_t s=0;
  for(long i=0;i<50000000;i++){ x=x*6364136223846793005ULL+1442695040888963407ULL; s+=p[(x>>11)%cnt]; }
  double t2=now();
  printf("mode=%d size=%zuMB touch=%.3fs random_50M=%.3fs (%.1f ns/access) sum=%lu\n",mode,mb,t1-t0,t2-t1,(t2-t1)/5e7*1e9,(unsigned long)s);
  FILE*f=fopen("/proc/self/smaps_rollup","r");char l[256];
  while(fgets(l,sizeof l,f)) if(strstr(l,"AnonHugePages")||strstr(l,"Rss:")) fputs(l,stdout);
  return 0;
}
