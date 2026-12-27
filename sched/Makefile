# gz302ea-sched 标准接口层构建
# 开发：make            （动态链接）
#       make static     （静态单二进制，部署推荐；机上无 libc.a 时 install.sh 自动回退动态）
CC ?= gcc
CFLAGS ?= -O2 -std=c11 -Wall -Wextra
LDFLAGS ?=

all: gz302ea-sched gz302ea-ctl

gz302ea-sched: gz302ea-sched.c
	$(CC) $(CFLAGS) $(LDFLAGS) -o $@ $<

gz302ea-ctl: gz302ea-ctl.c
	$(CC) $(CFLAGS) $(LDFLAGS) -o $@ $<

static:
	$(MAKE) all LDFLAGS="-static"

clean:
	rm -f gz302ea-sched gz302ea-ctl

.PHONY: all static clean