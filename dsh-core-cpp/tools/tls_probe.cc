#include <dlfcn.h>
#include <stdio.h>

int main() {
  const char* names[] = {"libssl.so", "libssl.so.3", "libssl.so.1.1"};
  for (const char* n : names) {
    void* h = dlopen(n, RTLD_NOW);
    if (h == nullptr) { printf("%s: %s\n", n, dlerror()); continue; }
    const char* syms[] = {"SSL_CTX_new", "SSL_new", "SSL_set_fd", "SSL_connect",
                          "SSL_read", "SSL_write", "TLS_client_method",
                          "SSL_CTX_set_default_verify_paths", "SSL_get_error",
                          "SSL_ctrl", "SSL_CTX_ctrl"};
    printf("%s: ", n);
    for (const char* s : syms) printf("%s=%d ", s, dlsym(h, s) != nullptr);
    void* cv = dlopen("libcrypto.so", RTLD_NOW);
    printf("| crypto=%d\n", cv != nullptr);
    if (cv) {
      printf("  ASN1: %d X509: %d\n", dlsym(cv, "ASN1_item_d2i") != nullptr,
             dlsym(cv, "X509_free") != nullptr);
    }
  }
  return 0;
}
