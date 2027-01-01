PROG    = access-watch
SRCS    = access-watch.c
OBJS    = $(SRCS:.c=.o)
DEPS    = $(OBJS:.o=.d)

PREFIX ?= /usr/local
BINDIR ?= $(PREFIX)/bin

INSTALL ?= install
CFLAGS  ?= -O2 -g
WARN     = -Wall -Wextra

all: $(PROG)

$(PROG): $(OBJS)
	$(CC) $(CFLAGS) $(LDFLAGS) -o $@ $(OBJS) $(LDLIBS)

%.o: %.c
	$(CC) $(CPPFLAGS) -MMD -MP $(WARN) $(CFLAGS) -c -o $@ $<

install: $(PROG)
	$(INSTALL) -d $(DESTDIR)$(BINDIR)
	$(INSTALL) -m 755 $(PROG) $(DESTDIR)$(BINDIR)/$(PROG)

uninstall:
	$(RM) $(DESTDIR)$(BINDIR)/$(PROG)

clean:
	$(RM) $(PROG) $(OBJS) $(DEPS)

-include $(DEPS)

.PHONY: all install uninstall clean
.DELETE_ON_ERROR:
