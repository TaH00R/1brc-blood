#define _GNU_SOURCE
#include <immintrin.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <stdatomic.h>
// ra FILE T AHEAD_BLOCKS : 2MB windows, fadvise(WILLNEED) AHEAD blocks in front
static size_t n,W=2<<20,A;static atomic_size_t nx;static int f;static _Atomic long sink;
static void*w(void*a){__m256i s=_mm256_setzero_si256();for(;;){size_t o=atomic_fetch_add(&nx,W);if(o>=n)break;size_t l=n-o<W?n-o:W;
if(A)posix_fadvise(f,o+A*W,W,POSIX_FADV_WILLNEED);
char*d=mmap(0,l,1,MAP_PRIVATE,f,o);for(size_t i=0;i+32<=l;i+=32)s=_mm256_xor_si256(s,_mm256_loadu_si256((void*)(d+i)));munmap(d,l);}sink+=_mm256_movemask_epi8(s);return 0;}
int main(int c,char**v){f=open(v[1],0);struct stat s;fstat(f,&s);n=s.st_size;int T=atoi(v[2]);A=atoi(v[3]);
if(A)for(size_t i=0;i<A;i++)posix_fadvise(f,i*W,W,POSIX_FADV_WILLNEED);
pthread_t p[64];for(int i=0;i<T;i++)pthread_create(p+i,0,w,0);for(int i=0;i<T;i++)pthread_join(p[i],0);}
