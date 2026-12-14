#include <dlfcn.h>
#include <stdio.h>

int main() {
  void* h = dlopen("libssl.so", RTLD_NOW);
  if (!h) { printf("no libssl\n"); return 1; }
  const char* syms[] = {
    "TLS_client_method", "SSL_CTX_new", "SSL_CTX_free", "SSL_CTX_set_verify",
    "SSL_CTX_set_default_verify_paths", "SSL_CTX_set_options",
    "SSL_new", "SSL_free", "SSL_set_fd", "SSL_connect", "SSL_shutdown",
    "SSL_read", "SSL_write", "SSL_get_error", "SSL_ctrl",
    "SSL_set1_host", "SSL_get_verify_result", "SSL_get0_param",
    "SSL_CTX_set_default_verify_dir", "ERR_get_error", "ERR_error_string_n",
    "OPENSSL_init_ssl", "SSL_CTX_set_cipher_list", "SSL_CIPHER_get_name",
    "SSL_get_current_cipher", "SSL_pending", "SSL_CTX_set_min_proto_version",
  };
  for (const char* s : syms) printf("%s=%d\n", s, dlsym(h, s) != nullptr);
  void* cv = dlopen("libcrypto.so", RTLD_NOW);
  const char* csyms[] = {"X509_VERIFY_PARAM_set1_host", "X509_VERIFY_PARAM_set_flags",
                         "X509_STORE_set_flags", "ERR_error_string_n"};
  for (const char* s : csyms) printf("crypto:%s=%d\n", s, cv ? (dlsym(cv, s) != nullptr) : 0);
  return 0;
}
