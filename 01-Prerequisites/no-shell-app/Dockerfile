FROM gcc:13 AS build
RUN printf '%s\n' \
  '#include <stdio.h>' \
  '#include <string.h>' \
  '#include <unistd.h>' \
  '#include <sys/socket.h>' \
  '#include <netinet/in.h>' \
  'int main(void) {' \
  '  int srv = socket(AF_INET, SOCK_STREAM, 0);' \
  '  int one = 1; setsockopt(srv, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);' \
  '  struct sockaddr_in a = {0};' \
  '  a.sin_family = AF_INET; a.sin_addr.s_addr = INADDR_ANY; a.sin_port = htons(3000);' \
  '  bind(srv, (struct sockaddr*)&a, sizeof a); listen(srv, 8);' \
  '  while (1) {' \
  '    int c = accept(srv, 0, 0);' \
  '    if (c < 0) continue;' \
  '    char buf[2048]; read(c, buf, sizeof buf - 1);' \
  '    const char* body = "Note Keeper (no-shell app)";' \
  '    char out[512];' \
  '    int n = snprintf(out, sizeof out,' \
  '      "HTTP/1.1 200 OK\\r\\nContent-Type: text/plain\\r\\nContent-Length: %zu\\r\\nConnection: close\\r\\n\\r\\n%s",' \
  '      strlen(body), body);' \
  '    write(c, out, n); close(c);' \
  '  }' \
  '}' > server.c
RUN gcc -static -O2 -o /server server.c

FROM scratch
COPY --from=build /server /server
CMD ["/server"]