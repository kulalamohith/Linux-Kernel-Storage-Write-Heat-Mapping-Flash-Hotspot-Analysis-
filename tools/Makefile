CFLAGS ?= -O2 -Wall -Wextra -static
CC     ?= gcc

# aarch64 static build for the QCS605 target:
#   make CC=aarch64-linux-gnu-gcc heatctl-arm64

all: heatctl

heatctl: heatctl.c
	$(CC) $(CFLAGS) -o $@ $<

heatctl-arm64: heatctl.c
	aarch64-linux-gnu-gcc $(CFLAGS) -o $@ $<

clean:
	rm -f heatctl heatctl-arm64 *.png *.csv

.PHONY: all clean
