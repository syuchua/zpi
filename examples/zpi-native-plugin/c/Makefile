ZPI_INCLUDE ?= ../../../include
UNAME_S := $(shell uname -s)
ifeq ($(UNAME_S),Darwin)
  EXT := dylib
else
  EXT := so
endif

TARGET := libzpi-native-hello.$(EXT)

all: $(TARGET)

$(TARGET): hello_plugin.c
	$(CC) -std=c11 -O2 -Wall -Wextra -Werror -shared -fPIC -I"$(ZPI_INCLUDE)" $< -o $@

clean:
	rm -f libzpi-native-hello.dylib libzpi-native-hello.so

.PHONY: all clean
