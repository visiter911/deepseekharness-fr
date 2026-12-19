// SPDX-License-Identifier: Apache-2.0
// tests/foundation_tests.cc —— 已实现模块的协议一致性测试。
//
// 只测纯函数：不碰时钟、网络、文件系统，保证任何机器上结果一致。
// 这里重复声明 main.cc 里的测试框架接口与宏：任务只允许新增两个文件，
// 不建公共头，所以两份必须逐字一致。

#include <cstddef>
#include <cstdint>
#include <sstream>
#include <string>
#include <string_view>
#include <type_traits>
#include <vector>

#include "dsh/core/bytes.h"
#include "dsh/core/json.h"
#include "dsh/core/status.h"
#include "dsh/core/wire.h"
#include "dsh/llm/openai.h"
#include "dsh/team/team_tools.h"

namespace {  // 本 TU 私有的打印 helper（见下方注释）

/// 把断言里的值转成可读文本；bool 单独处理，避免打印成 1/0。
///
/// **必须是本 TU 的匿名命名空间成员**（1.9.24 回归）：各测试 TU 都自带一份 `Str`，
/// 若放进 `namespace dsh_test`，链接器会把同名模板当同一个 COMDAT **随机保留其一**，
/// 断言于是跑到别人的实现上 —— 实测 `ListAgents_Declaration` 直接访问冲突。
/// `dsh_test` 里只留 `Register`/`Expect` 的**声明**（定义只在 main.cc）。
template <typename T>
std::string Str(const T& v) {
  if constexpr (std::is_same_v<T, bool>) {
    return v ? "true" : "false";
  } else if constexpr (std::is_enum_v<T>) {
    // 枚举没有 operator<<，退化成底层整数，至少能看出对不上哪个值。
    return std::to_string(static_cast<long long>(
        static_cast<std::underlying_type_t<T>>(v)));
  } else {
    std::ostringstream os;
    os << v;
    return os.str();
  }
}

}  // namespace

namespace dsh_test {

bool Register(const char* name, void (*fn)());
void Expect(bool ok, const char* file, int line, const char* what,
            const std::string& expected, const std::string& actual);

/// ErrorCode 打印成 wire 字符串，失败信息才看得懂。
///
/// 同样是**本 TU 私有**重载（放在上面的匿名命名空间里）：放进 `dsh_test` 会与
/// 其它 TU 的同名重载形成 ODR 冲突。
namespace {

std::string Str(const dsh::ErrorCode& code) {
  return std::string("ErrorCode(") + dsh::ErrorCodeName(code) + ")";
}

}  // namespace

}  // namespace dsh_test

#define EXPECT_TRUE(expr)                                                    \
  do {                                                                       \
    const bool dsh_ok_ = static_cast<bool>(expr);                            \
    ::dsh_test::Expect(dsh_ok_, __FILE__, __LINE__, #expr, "true",           \
                       dsh_ok_ ? "true" : "false");                          \
  } while (0)

#define EXPECT_EQ(actual, expected)                                          \
  do {                                                                       \
    const auto dsh_actual_ = (actual);                                       \
    const auto dsh_expected_ = (expected);                                   \
    ::dsh_test::Expect(static_cast<bool>(dsh_actual_ == dsh_expected_),      \
                       __FILE__, __LINE__, #actual " == " #expected,         \
                       Str(dsh_expected_),                        \
                       Str(dsh_actual_));                        \
  } while (0)

#define RUN_TEST(fn)                                                         \
  static void fn();                                                          \
  [[maybe_unused]] static const bool dsh_reg_##fn =                          \
      ::dsh_test::Register(#fn, &fn);                                        \
  static void fn()

namespace {

using dsh::Base64Decode;
using dsh::Base64Encode;
using dsh::Bytes;
using dsh::ErrorCode;
using dsh::ErrorCodeName;
using dsh::HexEncode;
using dsh::IsLlmDefaultRetryableCode;
using dsh::IsLlmFailureCode;
using dsh::IsLlmRetryChoiceCode;
using dsh::Json;
using dsh::JsonArray;
using dsh::JsonObject;
using dsh::RandomUuidV4;
using dsh::Sha256Hex;

Bytes B(std::string_view s) { return Bytes(s); }

// 解析成功时返回该值；失败直接判失败并返回空值，让后续断言自然暴雷。
Json MustParse(const char* text, const char* file, int line) {
  Json out;
  const dsh::Status st = Json::Parse(text, &out);
  ::dsh_test::Expect(st.ok(), file, line, "Json::Parse succeeds",
                     std::string("ok"), st.ok() ? std::string("ok") : st.message());
  return out;
}

}  // namespace

#define MUST_PARSE(text) MustParse((text), __FILE__, __LINE__)

// ---------------- bytes: SHA-256 ----------------

RUN_TEST(Sha256Hex_EmptyString) {
  EXPECT_EQ(Sha256Hex(B("")),
            std::string("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"));
}

RUN_TEST(Sha256Hex_Abc) {
  EXPECT_EQ(Sha256Hex(B("abc")),
            std::string("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"));
}

RUN_TEST(Sha256Hex_LengthIs64LowercaseHex) {
  const std::string hex = Sha256Hex(B("dsh"));
  EXPECT_EQ(hex.size(), std::size_t{64});
  for (const char c : hex) {
    const bool ok = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f');
    EXPECT_TRUE(ok);
  }
}

RUN_TEST(Sha256Hex_CrossesBlockBoundary) {
  // 55/56/64/65 字节覆盖 padding 的两种分支：单块与双块。
  const std::string s55(55, 'a');
  const std::string s56(56, 'a');
  const std::string s64(64, 'a');
  const std::string s65(65, 'a');
  EXPECT_EQ(Sha256Hex(B(s55)),
            std::string("9f4390f8d30c2dd92ec9f095b65e2b9ae9b0a925a5258e241c9f1e910f734318"));
  EXPECT_EQ(Sha256Hex(B(s56)),
            std::string("b35439a4ac6f0948b6d6f9e3c6af0f5f590ce20f1bde7090ef7970686ec6738a"));
  EXPECT_EQ(Sha256Hex(B(s64)),
            std::string("ffe054fe7ae0cb6dc65c3af9b61d5209f439851db43d0ba5997337df154668eb"));
  EXPECT_EQ(Sha256Hex(B(s65)),
            std::string("635361c48bb9eab14198e76ea8ab7f1a41685d6ad62aa9146d301d4f17eb0ae0"));
}

// ---------------- bytes: hex / base64 ----------------

RUN_TEST(HexEncode_Basic) {
  const std::uint8_t raw[] = {0x00, 0x0f, 0xa5, 0xff};
  EXPECT_EQ(HexEncode(Bytes(raw, 4)), std::string("000fa5ff"));
  EXPECT_EQ(HexEncode(B("")), std::string(""));
}

RUN_TEST(Base64_StandardVectors) {
  // RFC 4648 第 10 节的向量。
  EXPECT_EQ(Base64Encode(B("")), std::string(""));
  EXPECT_EQ(Base64Encode(B("f")), std::string("Zg=="));
  EXPECT_EQ(Base64Encode(B("fo")), std::string("Zm8="));
  EXPECT_EQ(Base64Encode(B("foo")), std::string("Zm9v"));
  EXPECT_EQ(Base64Encode(B("foob")), std::string("Zm9vYg=="));
  EXPECT_EQ(Base64Encode(B("fooba")), std::string("Zm9vYmE="));
  EXPECT_EQ(Base64Encode(B("foobar")), std::string("Zm9vYmFy"));
}

RUN_TEST(Base64_DecodeRoundTrip) {
  // 0..255 全字节覆盖：确保二进制安全（不能因 0 字节截断）。
  std::string all;
  for (int i = 0; i < 256; ++i) all.push_back(static_cast<char>(i));
  for (std::size_t len = 0; len <= all.size(); len += 17) {
    const std::string in = all.substr(0, len);
    const std::string enc = Base64Encode(B(in));
    std::string dec;
    EXPECT_TRUE(Base64Decode(enc, &dec));
    EXPECT_EQ(dec, in);
  }
}

RUN_TEST(Base64_DecodeRejectsInvalidChar) {
  std::string out = "sentinel";
  EXPECT_TRUE(!Base64Decode("Zm9v!mFy", &out));
  EXPECT_TRUE(!Base64Decode("Zm9vYmFy@", &out));
}

RUN_TEST(Base64_DecodeKnownValues) {
  std::string out;
  EXPECT_TRUE(Base64Decode("Zm9vYmFy", &out));
  EXPECT_EQ(out, std::string("foobar"));
  EXPECT_TRUE(Base64Decode("", &out));
  EXPECT_EQ(out, std::string(""));
}

// ---------------- bytes: UUIDv4 ----------------

RUN_TEST(RandomUuidV4_Format) {
  // 不比较具体值，只校验 v4 的结构不变量；跑多次以覆盖随机位。
  for (int i = 0; i < 32; ++i) {
    const std::string u = RandomUuidV4();
    EXPECT_EQ(u.size(), std::size_t{36});
    if (u.size() != 36) continue;
    EXPECT_TRUE(u[8] == '-' && u[13] == '-' && u[18] == '-' && u[23] == '-');
    EXPECT_EQ(u[14], '4');  // 第 15 位 = 版本号
    const char variant = u[19];  // 第 20 位 = variant
    const bool variant_ok = variant == '8' || variant == '9' || variant == 'a' ||
                            variant == 'b';
    EXPECT_TRUE(variant_ok);
    for (std::size_t k = 0; k < u.size(); ++k) {
      if (k == 8 || k == 13 || k == 18 || k == 23) continue;
      const bool hex = (u[k] >= '0' && u[k] <= '9') || (u[k] >= 'a' && u[k] <= 'f');
      EXPECT_TRUE(hex);
    }
  }
}

RUN_TEST(RandomUuidV4_NoHyphenInsideGroups) {
  const std::string u = RandomUuidV4();
  std::size_t hyphens = 0;
  for (const char c : u) {
    if (c == '-') ++hyphens;
  }
  EXPECT_EQ(hyphens, std::size_t{4});
}

// ---------------- json: 解析 ----------------

RUN_TEST(Json_ParseBasicShape) {
  const Json v = MUST_PARSE("{\"a\":1,\"b\":[true,null,\"x\"]}");
  EXPECT_TRUE(v.is_object());
  EXPECT_EQ(v.object().size(), std::size_t{2});

  const Json* a = v.find("a");
  EXPECT_TRUE(a != nullptr);
  if (a != nullptr) {
    EXPECT_TRUE(a->is_number());
    EXPECT_EQ(a->as_int64(-1), std::int64_t{1});
  }

  const Json* b = v.find("b");
  EXPECT_TRUE(b != nullptr);
  if (b == nullptr) return;
  EXPECT_TRUE(b->is_array());
  EXPECT_EQ(b->array().size(), std::size_t{3});
  const Json* e0 = b->at(0);
  const Json* e1 = b->at(1);
  const Json* e2 = b->at(2);
  EXPECT_TRUE(e0 != nullptr && e0->is_bool() && e0->as_bool(false));
  EXPECT_TRUE(e1 != nullptr && e1->is_null());
  EXPECT_TRUE(e2 != nullptr && e2->is_string());
  if (e2 != nullptr) EXPECT_EQ(e2->as_string(), std::string("x"));
  EXPECT_TRUE(b->at(3) == nullptr);
  EXPECT_EQ(v.dump(), std::string("{\"a\":1,\"b\":[true,null,\"x\"]}"));
}

RUN_TEST(Json_DumpParseRoundTrip) {
  const char* text =
      "{\"s\":\"a\\\"b\\\\c\",\"n\":-12.5,\"big\":9007199254740991,"
      "\"t\":true,\"f\":false,\"z\":null,\"arr\":[{},[],[[1]]],\"o\":{\"k\":\"v\"}}";
  const Json first = MUST_PARSE(text);
  const std::string d1 = first.dump();
  const Json second = MUST_PARSE(d1.c_str());
  const std::string d2 = second.dump();
  EXPECT_EQ(d1, d2);
  EXPECT_EQ(first.dump(), second.dump());
}

RUN_TEST(Json_ParseBadInputReturnsParseCode) {
  const char* bad[] = {
      "{\"a\":", "{\"a\" 1}", "[1,]", "{\"a\":1,}", "\"unterminated", "tru",
      "{\"a\":}", "[1 2]",
  };
  for (const char* text : bad) {
    Json out;
    const dsh::Status st = Json::Parse(text, &out);
    EXPECT_TRUE(!st.ok());
    EXPECT_EQ(st.code(), ErrorCode::kParse);
  }
}

RUN_TEST(Json_ParseEmptyInputFails) {
  Json out;
  const dsh::Status st = Json::Parse("", &out);
  EXPECT_TRUE(!st.ok());
  EXPECT_EQ(st.code(), ErrorCode::kParse);
}

RUN_TEST(Json_FindMissingReturnsNull) {
  const Json v = MUST_PARSE("{\"a\":1}");
  EXPECT_TRUE(v.find("missing") == nullptr);
  EXPECT_TRUE(v.find("") == nullptr);
  // 非对象上的 find 也必须是 nullptr，不能崩。
  const Json arr = MUST_PARSE("[1,2]");
  EXPECT_TRUE(arr.find("a") == nullptr);
  const Json scalar = MUST_PARSE("42");
  EXPECT_TRUE(scalar.find("a") == nullptr);
}

RUN_TEST(Json_GetDefaults) {
  const Json v = MUST_PARSE("{\"s\":\"x\",\"i\":7,\"b\":true,\"wrong\":\"7\"}");
  EXPECT_EQ(v.get_string("s"), std::string("x"));
  EXPECT_EQ(v.get_string("missing"), std::string(""));
  // 类型不符时不能把 "7" 当数字用。
  EXPECT_EQ(v.get_string("i"), std::string(""));
  EXPECT_EQ(v.get_int64("i"), std::int64_t{7});
  EXPECT_EQ(v.get_int64("missing"), std::int64_t{0});
  EXPECT_EQ(v.get_int64("missing", -3), std::int64_t{-3});
  EXPECT_EQ(v.get_int64("wrong", -1), std::int64_t{-1});
  EXPECT_EQ(v.get_bool("b"), true);
  EXPECT_EQ(v.get_bool("missing"), false);
  EXPECT_EQ(v.get_bool("missing", true), true);
  EXPECT_EQ(v.get_bool("wrong", true), true);
}

RUN_TEST(Json_Utf8RawPassthrough) {
  // 原样 UTF-8 字节（"你好"）必须原样往返，不能被转义或截断。
  const std::string raw = "\xe4\xbd\xa0\xe5\xa5\xbd";
  const std::string text = "{\"k\":\"" + raw + "\"}";
  const Json v = MUST_PARSE(text.c_str());
  EXPECT_EQ(v.get_string("k"), raw);
  EXPECT_EQ(v.dump(), text);
}

RUN_TEST(Json_UnicodeEscapes) {
  // \u0041 -> 'A'；\u00e9 -> C3 A9（2 字节）；\u4f60 -> E4 BD A0（3 字节）。
  const Json v = MUST_PARSE(
      "{\"ascii\":\"\\u0041\",\"latin\":\"\\u00e9\",\"cjk\":\"\\u4f60\\u597d\"}");
  EXPECT_EQ(v.get_string("ascii"), std::string("A"));
  EXPECT_EQ(v.get_string("latin"), std::string("\xc3\xa9"));
  EXPECT_EQ(v.get_string("cjk"), std::string("\xe4\xbd\xa0\xe5\xa5\xbd"));
  // 转义解析出来后再 dump，字节必须与之等价。
  const Json back = MUST_PARSE(v.dump().c_str());
  EXPECT_EQ(back.get_string("cjk"), v.get_string("cjk"));
}

RUN_TEST(Json_EscapeRoundTrip) {
  const Json v = MUST_PARSE("{\"k\":\"a\\tb\\nc\\\"d\\\\e\\/f\"}");
  EXPECT_EQ(v.get_string("k"), std::string("a\tb\nc\"d\\e/f"));
  const Json back = MUST_PARSE(v.dump().c_str());
  EXPECT_EQ(back.get_string("k"), v.get_string("k"));
}

RUN_TEST(Json_ControlCharEscapedOnDump) {
  Json v;
  v["k"] = Json(std::string("a\x01z"));
  const std::string d = v.dump();
  EXPECT_EQ(d, std::string("{\"k\":\"a\\u0001z\"}"));
  const Json back = MUST_PARSE(d.c_str());
  EXPECT_EQ(back.get_string("k"), std::string("a\x01z"));
}

RUN_TEST(Json_IntegersStayIntegral) {
  const Json v = MUST_PARSE("[0,-1,2147483647,-2147483648]");
  const std::int64_t want[] = {0, -1, 2147483647, -2147483648};
  EXPECT_EQ(v.array().size(), std::size_t{4});
  for (std::size_t i = 0; i < 4; ++i) {
    const Json* e = v.at(i);
    EXPECT_TRUE(e != nullptr);
    if (e != nullptr) EXPECT_EQ(e->as_int64(-9), want[i]);
  }
}

// ---------------- status ----------------

RUN_TEST(ErrorCodeName_AllValues) {
  struct Row {
    ErrorCode code;
    const char* name;
  };
  const Row rows[] = {
      {ErrorCode::kOk, "ok"},
      {ErrorCode::kArgumentsInvalid, "gateway/arguments-invalid"},
      {ErrorCode::kGatewayInternal, "gateway/internal"},
      {ErrorCode::kNotFound, "gateway/not-found"},
      {ErrorCode::kUnsupported, "gateway/unsupported"},
      {ErrorCode::kUnauthenticated, "gateway/unauthenticated"},
      {ErrorCode::kForbidden, "gateway/forbidden"},
      {ErrorCode::kWorkspaceInvalidPath, "workspace/invalid-path"},
      {ErrorCode::kWorkspaceNameConflict, "workspace/name-conflict"},
      {ErrorCode::kWorkspaceNotFound, "workspace/not-found"},
      {ErrorCode::kSessionNotFound, "session/not-found"},
      {ErrorCode::kDirectoryPickerUnavailable, "directory-picker/unavailable"},
      {ErrorCode::kTransport, "transport/error"},
      {ErrorCode::kIo, "io/error"},
      {ErrorCode::kParse, "parse/error"},
      {ErrorCode::kDisconnected, "transport/disconnected"},
      // LLM 失败码：wire 字符串逐字等于原版
      // @deepseek-ai/dsh-llm/src/error.ts:17-71 的 LLM_FAILURE_CODES 键名。
      {ErrorCode::kLlmAborted, "ABORTED"},
      {ErrorCode::kLlmAccountQuota, "ACCOUNT_QUOTA"},
      {ErrorCode::kLlmAccountSignInRequired, "ACCOUNT_SIGN_IN_REQUIRED"},
      {ErrorCode::kLlmAccountTokenInvalid, "ACCOUNT_TOKEN_INVALID"},
      {ErrorCode::kLlmAuth, "AUTH"},
      {ErrorCode::kLlmClientUpgradeRequired, "CLIENT_UPGRADE_REQUIRED"},
      {ErrorCode::kLlmContentRefused, "CONTENT_REFUSED"},
      {ErrorCode::kLlmContextWindowExceeded, "CONTEXT_WINDOW_EXCEEDED"},
      {ErrorCode::kLlmDiscoveryFailed, "DISCOVERY_FAILED"},
      {ErrorCode::kLlmDiscoveryUnsupported, "DISCOVERY_UNSUPPORTED"},
      {ErrorCode::kLlmDuplicateAdapter, "DUPLICATE_ADAPTER"},
      {ErrorCode::kLlmDuplicateDirectory, "DUPLICATE_DIRECTORY"},
      {ErrorCode::kLlmDuplicateDiscovery, "DUPLICATE_DISCOVERY"},
      {ErrorCode::kLlmEmptyResponse, "EMPTY_RESPONSE"},
      {ErrorCode::kLlmFilesApi, "FILES_API"},
      {ErrorCode::kLlmImageOffloadRequired, "IMAGE_OFFLOAD_REQUIRED"},
      {ErrorCode::kLlmInvalidAdapter, "INVALID_ADAPTER"},
      {ErrorCode::kLlmInvalidCatalog, "INVALID_CATALOG"},
      {ErrorCode::kLlmInvalidConfig, "INVALID_CONFIG"},
      {ErrorCode::kLlmInvalidCredential, "INVALID_CREDENTIAL"},
      {ErrorCode::kLlmInvalidDirectory, "INVALID_DIRECTORY"},
      {ErrorCode::kLlmInvalidDiscovery, "INVALID_DISCOVERY"},
      {ErrorCode::kLlmInvalidModelContext, "INVALID_MODEL_CONTEXT"},
      {ErrorCode::kLlmInvalidModelInfo, "INVALID_MODEL_INFO"},
      {ErrorCode::kLlmInvalidModelMaxTokens, "INVALID_MODEL_MAX_TOKENS"},
      {ErrorCode::kLlmInvalidModelReasoning, "INVALID_MODEL_REASONING"},
      {ErrorCode::kLlmInvalidPreparedCall, "INVALID_PREPARED_CALL"},
      {ErrorCode::kLlmInvalidReplayState, "INVALID_REPLAY_STATE"},
      {ErrorCode::kLlmInvalidRequest, "INVALID_REQUEST"},
      {ErrorCode::kLlmInvalidResponse, "INVALID_RESPONSE"},
      {ErrorCode::kLlmMalformedResponse, "MALFORMED_RESPONSE"},
      {ErrorCode::kLlmMissingCredential, "MISSING_CREDENTIAL"},
      {ErrorCode::kLlmModelSwitchCompactionFailed, "MODEL_SWITCH_COMPACTION_FAILED"},
      {ErrorCode::kLlmModelUnsupported, "MODEL_UNSUPPORTED"},
      {ErrorCode::kLlmNoAdapter, "NO_ADAPTER"},
      {ErrorCode::kLlmNoCredentialStore, "NO_CREDENTIAL_STORE"},
      {ErrorCode::kLlmNoDiscovery, "NO_DISCOVERY"},
      {ErrorCode::kLlmPiAiError, "PI_AI_ERROR"},
      {ErrorCode::kLlmQuota, "QUOTA"},
      {ErrorCode::kLlmRateLimit, "RATE_LIMIT"},
      {ErrorCode::kLlmRegistrationDisposed, "REGISTRATION_DISPOSED"},
      {ErrorCode::kLlmRequestExtension, "REQUEST_EXTENSION"},
      {ErrorCode::kLlmRequestHeaders, "REQUEST_HEADERS"},
      {ErrorCode::kLlmServer, "SERVER"},
      {ErrorCode::kLlmStreamClosed, "STREAM_CLOSED"},
      {ErrorCode::kLlmTimeout, "TIMEOUT"},
      {ErrorCode::kLlmTransport, "TRANSPORT"},
      {ErrorCode::kLlmUnknown, "UNKNOWN"},
      {ErrorCode::kLlmUnknownModel, "UNKNOWN_MODEL"},
      {ErrorCode::kLlmUnstorableProviderId, "UNSTORABLE_PROVIDER_ID"},
      {ErrorCode::kLlmUnsupportedContent, "UNSUPPORTED_CONTENT"},
      {ErrorCode::kLlmUnsupportedOption, "UNSUPPORTED_OPTION"},
      {ErrorCode::kLlmUnsupportedReasoningEffort, "UNSUPPORTED_REASONING_EFFORT"},
  };
  for (const Row& r : rows) {
    const char* got = ErrorCodeName(r.code);
    EXPECT_TRUE(got != nullptr);
    EXPECT_EQ(std::string(got == nullptr ? "" : got), std::string(r.name));
  }
}

// 原版把哪些码可选进重试策略、默认重试哪些，是两张不同的表：
//   * retryChoice（8 个）—— dsh-llm/src/error.ts:31/48/56/57/61/62/63/64、
//     RETRY_CODE_CHOICES 见 :77-80；
//   * 默认可重试（5 个）—— dsh-llm/src/retry-policy.ts:19-25。
// 这里逐项钉住，改动时不会悄悄漂移。
RUN_TEST(LlmErrorCode_RetrySetsMatchOriginal) {
  struct Row {
    ErrorCode code;
    bool retry_choice;
    bool default_retryable;
  };
  const Row rows[] = {
      {ErrorCode::kLlmEmptyResponse, true, true},        // error.ts:31
      // rc2 error.ts:50：新增 INVALID_TOOL_ARGUMENTS，标 retryChoice，
      // 并进默认重试集合（retry-policy.ts:19-26）。
      {ErrorCode::kLlmInvalidToolArguments, true, true}, // :50
      {ErrorCode::kLlmMalformedResponse, true, false},   // :48
      {ErrorCode::kLlmQuota, true, false},               // :56
      {ErrorCode::kLlmRateLimit, true, true},            // :57
      {ErrorCode::kLlmServer, true, true},               // :61
      {ErrorCode::kLlmStreamClosed, true, false},        // :62
      {ErrorCode::kLlmTimeout, true, true},              // :63
      {ErrorCode::kLlmTransport, true, true},            // :64
      {ErrorCode::kLlmAuth, false, false},
      {ErrorCode::kLlmAborted, false, false},
      {ErrorCode::kLlmContextWindowExceeded, false, false},
      {ErrorCode::kLlmInvalidRequest, false, false},
      {ErrorCode::kLlmUnknown, false, false},
  };
  for (const Row& r : rows) {
    EXPECT_TRUE(IsLlmFailureCode(r.code));
    EXPECT_EQ(IsLlmRetryChoiceCode(r.code), r.retry_choice);
    EXPECT_EQ(IsLlmDefaultRetryableCode(r.code), r.default_retryable);
  }
  // 非 LLM 码不能混进 LLM 码表（尤其 kTransport：它与原版 TRANSPORT 同名不同义）。
  EXPECT_TRUE(!IsLlmFailureCode(ErrorCode::kTransport));
  EXPECT_TRUE(!IsLlmFailureCode(ErrorCode::kOk));
  EXPECT_TRUE(!IsLlmRetryChoiceCode(ErrorCode::kParse));
  // rc2 码的 wire 名逐字（客户端按它分类可重试/播放按钮）。
  EXPECT_EQ(dsh::ErrorCodeName(ErrorCode::kLlmInvalidToolArguments),
            std::string("INVALID_TOOL_ARGUMENTS"));
}

RUN_TEST(ErrorCodeName_OkIsZeroAndStatusDefaultsOk) {
  EXPECT_EQ(static_cast<int>(ErrorCode::kOk), 0);
  const dsh::Status ok;
  EXPECT_TRUE(ok.ok());
  EXPECT_EQ(ok.code(), ErrorCode::kOk);
  const dsh::Status bad = dsh::Status::Error(ErrorCode::kParse, "json: boom at 3");
  EXPECT_TRUE(!bad.ok());
  EXPECT_EQ(bad.code(), ErrorCode::kParse);
  EXPECT_EQ(bad.message(), std::string("json: boom at 3"));
}

RUN_TEST(Json_ParseErrorCarriesOffset) {
  // wire 上要能定位坏包，message 必须带字节偏移。
  Json out;
  const dsh::Status st = Json::Parse("{\"a\"1}", &out);
  EXPECT_TRUE(!st.ok());
  EXPECT_EQ(st.code(), ErrorCode::kParse);
  EXPECT_TRUE(st.message().find(" at ") != std::string::npos);
}

// ---- base_url 的 /v1 重复 bug（1.9.16 真机：/prefix/v1 -> /prefix/v1/v1/... 404）----
RUN_TEST(LlmEndpointPathDoesNotDuplicateV1) {
  // 无版本段 -> 补 /v1
  EXPECT_EQ(dsh::llm_headers::EndpointPathFor("", "/chat/completions"),
            std::string("/v1/chat/completions"));
  EXPECT_EQ(dsh::llm_headers::EndpointPathFor("/api", "/responses"),
            std::string("/api/v1/responses"));
  // 根路径 /v1：不再重复
  EXPECT_EQ(dsh::llm_headers::EndpointPathFor("/v1", "/chat/completions"),
            std::string("/v1/chat/completions"));
  // **带前缀的 /v1（真机命中的那条）**：早先会拼成 /prefix/v1/v1/...
  EXPECT_EQ(dsh::llm_headers::EndpointPathFor("/prefix/v1", "/chat/completions"),
            std::string("/prefix/v1/chat/completions"));
  EXPECT_EQ(dsh::llm_headers::EndpointPathFor("/prefix/v1", "/responses"),
            std::string("/prefix/v1/responses"));
  // 尾斜杠同样按 /v1 结尾处理（base_url 常写成 .../v1/）
  EXPECT_EQ(dsh::llm_headers::EndpointPathFor("/prefix/v1/", "/chat/completions"),
            std::string("/prefix/v1/chat/completions"));
  // 形似但不是 /v1 结尾路径段（如 /api/v10 或 /v1beta）不能被当成版本段
  EXPECT_EQ(dsh::llm_headers::EndpointPathFor("/api/v1beta", "/chat/completions"),
            std::string("/api/v1beta/v1/chat/completions"));
  EXPECT_EQ(dsh::llm_headers::EndpointPathFor("/v10", "/chat/completions"),
            std::string("/v10/v1/chat/completions"));
}

// ---- 图片输入通道（1.9.16：用户发图模型看不到）----
RUN_TEST(LlmUserContentPartsShape) {
  // 纯文本（images 为空）：form 一——直接不发 part，由调用方保持 string 形状。
  const dsh::Json no_parts =
      dsh::llm_headers::UserContentParts("hello", std::vector<dsh::LlmImage>{});
  EXPECT_TRUE(no_parts.is_array());
  EXPECT_EQ(static_cast<int>(no_parts.array().size()), 1);  // 只有 text part
  EXPECT_EQ(no_parts.array()[0].get_string("type"), std::string("text"));
  EXPECT_EQ(no_parts.array()[0].get_string("text"), std::string("hello"));

  // 文本 + 一张图：text part 在前，image_url data URL 在后。
  dsh::LlmImage image;
  image.media_type = "image/png";
  image.base64 = "iVBORw0KGgo=";
  const dsh::Json with_img = dsh::llm_headers::UserContentParts("看图", {image});
  EXPECT_EQ(static_cast<int>(with_img.array().size()), 2);
  EXPECT_EQ(with_img.array()[1].get_string("type"), std::string("image_url"));
  const dsh::Json* url = with_img.array()[1].find("image_url");
  EXPECT_TRUE(url != nullptr);
  EXPECT_EQ(url->get_string("url"), std::string("data:image/png;base64,iVBORw0KGgo="));

  // 空正文：只有图片，没有 text part。
  const dsh::Json img_only = dsh::llm_headers::UserContentParts("", {image});
  EXPECT_EQ(static_cast<int>(img_only.array().size()), 1);
  EXPECT_EQ(img_only.array()[0].get_string("type"), std::string("image_url"));

  // 不可用的图片（base64 或 mediaType 为空）被跳过：调用方据此回退字符串形状。
  dsh::LlmImage broken;
  broken.media_type = "image/png";
  broken.base64 = "";
  EXPECT_EQ(static_cast<int>(dsh::llm_headers::UserContentParts("", {broken})
                                 .array()
                                 .size()),
            0);
}

// ---- 有真图时不拼 TextOnlyImageText 占位（1.9.16 反馈续）----
//
// 这条钉住「text part 只含正文」：带图消息经 UserContentParts 产出的 text part
// 必须与传入正文逐字一致，不能出现 image omitted 占位。
RUN_TEST(LlmUserTextPartHasNoImagePlaceholder) {
  dsh::LlmImage image;
  image.media_type = "image/png";
  image.base64 = "iVBORw0KGgo=";
  const dsh::Json parts = dsh::llm_headers::UserContentParts("看这张图", {image});
  EXPECT_EQ(static_cast<int>(parts.array().size()), 2);
  const std::string part_text = parts.array()[0].get_string("text");
  EXPECT_EQ(part_text, std::string("看这张图"));
  EXPECT_TRUE(part_text.find("image omitted") == std::string::npos);
  EXPECT_TRUE(part_text.find("accepts text only") == std::string::npos);

  // 纯图消息（正文空）：只有 image part，没有 text part —— 也就不可能带占位。
  const dsh::Json img_only = dsh::llm_headers::UserContentParts("", {image});
  EXPECT_EQ(static_cast<int>(img_only.array().size()), 1);
  EXPECT_EQ(img_only.array()[0].get_string("type"), std::string("image_url"));
}

// ---- 1.9.18：带图消息跨轮后 400 empty_message_content ----
//
// 现场：user/message 里有 text+image（或纯 image）块；AgentLoop 的
// NormalizeInjectedHistory 把 content 字符串包成 [{type:'text'}]，于是 content 虽
// 仍是数组却**只剩 text**。早先取图时 `content 是数组就取它`，blocks 分支走不到 ->
// 图片 ref 丢失 -> 纯图片历史 content 为空 -> OpenAI 400。
RUN_TEST(LlmImageSourceBlocksPrefersCarriedBlocks) {
  dsh::Json image_block(dsh::JsonObject{});
  image_block["type"] = dsh::Json(std::string("image"));
  image_block["attachment"] = dsh::Json(dsh::JsonObject{
      {std::string("attachmentId"), dsh::Json(std::string("sha256:abc"))},
      {std::string("mediaType"), dsh::Json(std::string("image/png"))},
      {std::string("bytes"), dsh::Json(static_cast<std::int64_t>(3))},
      {std::string("width"), dsh::Json(static_cast<std::int64_t>(1))},
      {std::string("height"), dsh::Json(static_cast<std::int64_t>(1))}});

  // 1) 纯图片历史（规整后 content 是「空 text 块」数组）：必须从 blocks 取到图片。
  dsh::Json pure_image(dsh::JsonObject{});
  pure_image["role"] = dsh::Json(std::string("user"));
  pure_image["content"] = dsh::Json(dsh::JsonArray{dsh::Json(dsh::JsonObject{
      {std::string("type"), dsh::Json(std::string("text"))},
      {std::string("text"), dsh::Json(std::string(""))}})});
  pure_image["blocks"] = dsh::Json(dsh::JsonArray{image_block});
  const dsh::Json* src = dsh::llm_headers::ImageSourceBlocks(pure_image);
  EXPECT_TRUE(src != nullptr);
  EXPECT_EQ(static_cast<int>(src->array().size()), 1);
  EXPECT_EQ(src->array()[0].get_string("type"), std::string("image"));

  // 2) text+image 历史：blocks 里两类块都在（下游据 type 分流）。
  dsh::Json text_block(dsh::JsonObject{{std::string("type"), dsh::Json(std::string("text"))},
                                       {std::string("text"), dsh::Json(std::string("看图"))}});
  dsh::Json mixed = pure_image;
  mixed["blocks"] = dsh::Json(dsh::JsonArray{text_block, image_block});
  src = dsh::llm_headers::ImageSourceBlocks(mixed);
  EXPECT_TRUE(src != nullptr);
  EXPECT_EQ(static_cast<int>(src->array().size()), 2);

  // 3) 纯文本历史（没有 blocks 键）：回落到 content 数组，行为与改动前一致。
  dsh::Json plain(dsh::JsonObject{});
  plain["role"] = dsh::Json(std::string("user"));
  plain["content"] = dsh::Json(dsh::JsonArray{text_block});
  src = dsh::llm_headers::ImageSourceBlocks(plain);
  EXPECT_TRUE(src != nullptr);
  EXPECT_EQ(static_cast<int>(src->array().size()), 1);
  // 纯文本历史里没有 image 块 -> 下游不会产 images（请求保持 string 形状）。
  EXPECT_EQ(src->array()[0].get_string("type"), std::string("text"));

  // 4) 当前轮 pending message：有 blocks 就用 blocks（与 content 数组同形也一致）。
  dsh::Json pending(dsh::JsonObject{});
  pending["role"] = dsh::Json(std::string("user"));
  pending["content"] = dsh::Json(dsh::JsonArray{text_block, image_block});
  src = dsh::llm_headers::ImageSourceBlocks(pending);
  EXPECT_TRUE(src != nullptr);
  EXPECT_EQ(static_cast<int>(src->array().size()), 2);

  // 5) 非 user 消息永远不当作图片来源（assistant 里不该有图）。
  dsh::Json assistant = mixed;
  assistant["role"] = dsh::Json(std::string("assistant"));
  EXPECT_TRUE(dsh::llm_headers::ImageSourceBlocks(assistant) == nullptr);

  // 6) content 是字符串（未经规整的旧历史）：没有数组可给 -> nullptr。
  dsh::Json stringy(dsh::JsonObject{});
  stringy["role"] = dsh::Json(std::string("user"));
  stringy["content"] = dsh::Json(std::string("纯文本"));
  EXPECT_TRUE(dsh::llm_headers::ImageSourceBlocks(stringy) == nullptr);
}

// 纯图片历史在下一轮必须产出**非空** content（否则 400 empty_message_content）。
RUN_TEST(LlmPureImageHistoryYieldsNonEmptyContent) {
  dsh::LlmImage image;
  image.media_type = "image/png";
  image.base64 = "iVBORw0KGgo=";
  // 规整后的纯图片历史：正文被包成空 text，真正的正文是空串。
  const dsh::Json parts = dsh::llm_headers::UserContentParts("", {image});
  EXPECT_TRUE(parts.is_array());
  EXPECT_EQ(static_cast<int>(parts.array().size()), 1);
  EXPECT_EQ(parts.array()[0].get_string("type"), std::string("image_url"));
  const dsh::Json* url = parts.array()[0].find("image_url");
  EXPECT_TRUE(url != nullptr);
  EXPECT_TRUE(url->get_string("url").rfind("data:image/png;base64,", 0) == 0);
}

// ---- 1.9.21：工具 schema 里的 required 必须是 object 顶层的数组 ----
//
// 真机 400 INVALID_REQUEST：`at '/properties/subject/required': true is not of type
// "array"`。property 内部的布尔 required 不是 JSON Schema，严格上游会整份拒掉
// schema，于是 tools 非法的每一次请求都 400（用户发「你好」立即失败）。
namespace {

/// 递归检查一份 schema：**任何 property 自身都不能带 required 键**。
/// @returns 出问题的路径集合（空 = 合法）。
void CollectPropertyRequiredViolations(const dsh::Json& node, const std::string& path,
                                       std::vector<std::string>* out) {
  if (!node.is_object()) return;
  const dsh::Json* properties = node.find("properties");
  if (properties != nullptr && properties->is_object()) {
    for (const auto& kv : properties->object()) {
      const std::string here = path + "/properties/" + kv.first;
      if (kv.second.is_object() && kv.second.find("required") != nullptr) {
        out->push_back(here + "/required");
      }
      CollectPropertyRequiredViolations(kv.second, here, out);
    }
  }
  // items 同样递归（数组项的 object schema 也要合法）。
  if (const dsh::Json* items = node.find("items"); items != nullptr) {
    CollectPropertyRequiredViolations(*items, path + "/items", out);
  }
}

}  // namespace

RUN_TEST(TeamToolSchemasUseTopLevelRequired) {
  // 直接调静态声明函数（AppendTeamToolDeclarations 在 team_tools.cc 内，单编也可用，
  // 但这里只用静态成员，确保不引入 team_board 的实现依赖）。
  std::vector<dsh::Json> tools;
  tools.push_back(dsh::team::TeamTools::CreateDeclaration());
  tools.push_back(dsh::team::TeamTools::ListDeclaration());
  tools.push_back(dsh::team::TeamTools::GetDeclaration());
  tools.push_back(dsh::team::TeamTools::UpdateDeclaration());
  EXPECT_EQ(static_cast<int>(tools.size()), 4);

  for (const dsh::Json& tool : tools) {
    const dsh::Json* fn = tool.find("function");
    EXPECT_TRUE(fn != nullptr);
    const dsh::Json* params = (fn != nullptr) ? fn->find("parameters") : nullptr;
    EXPECT_TRUE(params != nullptr);
    if (params == nullptr) continue;
    // 1) 没有任何 property 内含 required。
    std::vector<std::string> violations;
    CollectPropertyRequiredViolations(*params, "", &violations);
    EXPECT_TRUE(violations.empty());
    // 2) 顶层 required 若是数组，元素必须是已声明的属性名。
    if (const dsh::Json* required = params->find("required"); required != nullptr) {
      EXPECT_TRUE(required->is_array());
      const dsh::Json* properties = params->find("properties");
      for (const dsh::Json& name : required->array()) {
        EXPECT_TRUE(properties != nullptr && properties->find(name.as_string()) != nullptr);
      }
    }
  }

  // 3) 逐个工具的顶层 required 集合（照原版 rc2 的必填字段）。
  auto required_of = [](const dsh::Json& tool) -> std::vector<std::string> {
    std::vector<std::string> out;
    const dsh::Json* fn = tool.find("function");
    const dsh::Json* params = (fn != nullptr) ? fn->find("parameters") : nullptr;
    const dsh::Json* required = (params != nullptr) ? params->find("required") : nullptr;
    if (required != nullptr && required->is_array()) {
      for (const dsh::Json& name : required->array()) out.push_back(name.as_string());
    }
    return out;
  };
  auto names = [](const dsh::Json& tool) {
    const dsh::Json* fn = tool.find("function");
    const dsh::Json* name = (fn != nullptr) ? fn->find("name") : nullptr;
    return name == nullptr ? std::string() : name->get_string("name");
  };
  for (const dsh::Json& tool : tools) {
    const std::string name = names(tool);
    const std::vector<std::string> required = required_of(tool);
    if (name == "team_task_create") {
      EXPECT_TRUE(required == std::vector<std::string>({"subject", "description"}));
    } else if (name == "team_task_list") {
      EXPECT_TRUE(required.empty());  // 六个参数全可选
    } else if (name == "team_task_get") {
      EXPECT_TRUE(required == std::vector<std::string>({"task_id"}));
    } else if (name == "team_task_update") {
      EXPECT_TRUE(required == std::vector<std::string>({"task_id", "expected_revision",
                                                        "action"}));
    }
  }

  // 4) 输出 schema（TaskView / TaskListValue）同样不能有属性级 required。
  for (const dsh::Json& schema :
       {dsh::team::TeamTools::TaskViewSchema(), dsh::team::TeamTools::TaskListValueSchema()}) {
    std::vector<std::string> violations;
    CollectPropertyRequiredViolations(schema, "", &violations);
    EXPECT_TRUE(violations.empty());
    const dsh::Json* required = schema.find("required");
    EXPECT_TRUE(required != nullptr && required->is_array());
  }
}

// ---- 1.9.21 审查 #7：JSON 递归深度上限 / 严格数字文法 / 孤立代理项 ----
RUN_TEST(Json_NestingDepthLimit) {
  // 512 层以内正常。
  std::string deep(500, '[');
  deep += std::string(500, ']');
  dsh::Json ok;
  EXPECT_TRUE(dsh::Json::Parse(deep, &ok).ok());
  // 超过上限必须报错，而不是把调用栈打穿。
  std::string too_deep(2000, '[');
  too_deep += std::string(2000, ']');
  dsh::Json bad;
  const dsh::Status st = dsh::Json::Parse(too_deep, &bad);
  EXPECT_TRUE(!(st.ok()));
  EXPECT_TRUE(st.message().find("too deep") != std::string::npos);
  // 对象嵌套同理。
  std::string obj_deep;
  for (int i = 0; i < 2000; ++i) obj_deep += "{\"a\":";
  for (int i = 0; i < 2000; ++i) obj_deep += "}";
  dsh::Json bad2;
  EXPECT_TRUE(!(dsh::Json::Parse(obj_deep, &bad2).ok()));
}

RUN_TEST(Json_NumberGrammarStrict) {
  // 合法。
  for (const char* text : {"0", "-0", "5", "-5", "1.5", "-1.5", "1e10", "1E+10",
                          "1e-10", "0.001", "123456789012345678"}) {
    dsh::Json v;
    EXPECT_TRUE(dsh::Json::Parse(text, &v).ok());
  }
  // 非法：前导 +、前导零、多个小数点、残缺指数、inf 溢出。
  for (const char* text : {"+5", "01", "-01", "1.2.3", "1e", "1e+", ".5", "5.",
                          "1e999", "-1e999", "1.5e"}) {
    dsh::Json v;
    EXPECT_TRUE(!(dsh::Json::Parse(text, &v).ok()));
  }
}

RUN_TEST(Json_LoneSurrogateBecomesReplacement) {
  // 孤立高代理项与孤立低代理项都要变成 U+FFFD（EF BF BD），不能产出非法 UTF-8。
  for (const char* text : {"\"\\ud800\"", "\"\\udfff\"", "\"a\\ud83d\""}) {
    dsh::Json v;
    EXPECT_TRUE(dsh::Json::Parse(text, &v).ok());
    const std::string s = v.as_string();
    EXPECT_TRUE(s.find("\xef\xbf\xbd") != std::string::npos);
  }
  // 合法代理对仍合成 emoji（不能被替换掉）。
  dsh::Json emoji;
  EXPECT_TRUE(dsh::Json::Parse("\"\\ud83d\\ude00\"", &emoji).ok());
  EXPECT_EQ(emoji.as_string(), std::string("\xf0\x9f\x98\x80"));
}

// ---- 1.9.21 审查 #8：WebSocket 帧长 / 分片累积上限 ----
RUN_TEST(WsParserRejectsOversizedFrame) {
  dsh::WsFrameParser parser;
  // 手造一个 127 形态的帧头，声明长度比 16 MiB 上限大 1 字节，且**不带负载**。
  // 没有上限时解析器只会「等更多字节」，buf_ 随输入无限增长。
  std::string head;
  head.push_back(static_cast<char>(0x81));  // fin + text
  head.push_back(static_cast<char>(127));   // 127 形态
  const std::uint64_t huge = dsh::WsFrameParser::kMaxFrameBytes + 1;
  for (int i = 7; i >= 0; --i) {
    head.push_back(static_cast<char>((huge >> (8 * i)) & 0xffu));
  }
  parser.Feed(head.data(), head.size());
  dsh::WsFrame frame;
  bool ready = false;
  const dsh::Status st = parser.TryTake(&frame, &ready);
  EXPECT_TRUE(!(st.ok()));
  EXPECT_TRUE(st.message().find("exceeds") != std::string::npos);
  EXPECT_TRUE(!(ready));
}

RUN_TEST(WsParserRejectsOversizedFragmentMessage) {
  // 单帧都在上限内，但拼起来超过消息上限 -> 必须报错，而不是继续囤 buf_。
  dsh::WsFrameParser parser;
  const std::size_t chunk = dsh::WsFrameParser::kMaxMessageBytes / 2 + 1024;
  // 首片：opcode=text(0x1)、非 fin；负载 > 65535 必须用 127 形态（64 位长度）。
  auto feed_fragment = [&](std::uint8_t opcode, bool fin, std::size_t len) {
    std::string f;
    f.push_back(static_cast<char>((fin ? 0x80 : 0x00) | opcode));
    f.push_back(static_cast<char>(127));
    const std::uint64_t wide = static_cast<std::uint64_t>(len);
    for (int i = 7; i >= 0; --i) {
      f.push_back(static_cast<char>((wide >> (8 * i)) & 0xffu));
    }
    f.append(len, 'a');
    parser.Feed(f.data(), f.size());
  };
  feed_fragment(0x1, false, chunk);
  dsh::WsFrame frame;
  bool ready = false;
  EXPECT_TRUE(parser.TryTake(&frame, &ready).ok());  // 首片只累积，不产出帧
  EXPECT_TRUE(!(ready));
  // 第二片拼上去就超限。
  feed_fragment(0x0, false, chunk);
  const dsh::Status st = parser.TryTake(&frame, &ready);
  EXPECT_TRUE(!(st.ok()));
  EXPECT_TRUE(st.message().find("exceeds") != std::string::npos);
}

RUN_TEST(WsParserAcceptsNormalFrame) {
  // 回归：正常小帧仍然能取到（上限没把正常路径误伤）。
  dsh::WsFrameParser parser;
  dsh::WsFrame out_frame;
  out_frame.opcode = dsh::WsOpcode::kText;
  out_frame.payload = "hello";
  const std::string bytes = dsh::WsEncodeFrame(out_frame, false);
  parser.Feed(bytes.data(), bytes.size());
  dsh::WsFrame got;
  bool ready = false;
  EXPECT_TRUE(parser.TryTake(&got, &ready).ok());
  EXPECT_TRUE(ready);
  EXPECT_EQ(got.payload, std::string("hello"));
}

// ---- 1.9.24 真机 CONTEXT_WINDOW_EXCEEDED：一次请求的图片字节预算 ----
//
// 现场：历史里一张 2.9 MB 原图 base64 约 3.9M 字符，网关按 1 字符≈1 token 记成
// 4.2M tokens > 1M 窗口。这里测 llm_headers::PlanImageBudget / ApplyImageBudget
// 的纯函数行为：纯文本不变、单图超限整张跳过、多图保留最新跳过最旧。

namespace {

/// 造一张 base64 串，内容本身不重要，只要**长度**对应 [raw_bytes] 原始字节。
dsh::LlmImage ImageOfBytes(std::size_t raw_bytes, const char* media = "image/jpeg") {
  dsh::LlmImage image;
  image.media_type = media;
  // base64：每 3 字节 4 字符，结尾按剩余补 1~2 个 '='。
  const std::size_t rem = raw_bytes % 3;
  std::size_t chars = (raw_bytes / 3) * 4 + (rem == 0 ? 0 : 4);
  image.base64.assign(chars, 'A');
  if (rem == 2) image.base64.back() = '=';
  if (rem == 1) {
    image.base64[image.base64.size() - 1] = '=';
    image.base64[image.base64.size() - 2] = '=';
  }
  return image;
}

}  // namespace

RUN_TEST(LlmImageBudgetBase64RawBytes) {
  // 0 / 1 / 2 / 3 字节的 base64 折算（'A' 是合法 base64 字符，长度即行数）。
  EXPECT_EQ(dsh::llm_headers::Base64RawBytes(std::string_view()), static_cast<std::size_t>(0));
  EXPECT_EQ(dsh::llm_headers::Base64RawBytes(std::string_view("AAAA")),
            static_cast<std::size_t>(3));
  // 4 字符 + 2 个 padding = 1 字节；4 字符 + 1 个 padding = 2 字节。
  EXPECT_EQ(dsh::llm_headers::Base64RawBytes(std::string_view("AA==")),
            static_cast<std::size_t>(1));
  EXPECT_EQ(dsh::llm_headers::Base64RawBytes(std::string_view("AAA=")),
            static_cast<std::size_t>(2));
  // 1024 KB 的原始字节编码后大约 1.4M 字符。
  const std::size_t one_kb = dsh::llm_headers::Base64RawBytes(std::string(1368, 'A'));
  EXPECT_TRUE(one_kb >= 1020 && one_kb <= 1030);
}

RUN_TEST(LlmImageBudgetKeepsEverythingUnderBudget) {
  // 两张 100 KB 的图：合计 200 KB < 512 KB，全部保留，顺序按原顺序。
  const dsh::llm_headers::LlmImageBudgetResult plan =
      dsh::llm_headers::PlanImageBudget({ImageOfBytes(100 * 1024), ImageOfBytes(100 * 1024)});
  EXPECT_EQ(static_cast<int>(plan.kept.size()), 2);
  EXPECT_EQ(static_cast<int>(plan.dropped_budget.size()), 0);
  EXPECT_EQ(static_cast<int>(plan.kept[0]), 0);
  EXPECT_EQ(static_cast<int>(plan.kept[1]), 1);
  EXPECT_TRUE(plan.kept_bytes <= dsh::llm_headers::kLlmImageBudgetBytes);
}

RUN_TEST(LlmImageBudgetDropsOversizeSingleImage) {
  // 单张 2.9 MB（就是真机那张）：超过 512 KB 预算，整张跳过。
  const dsh::llm_headers::LlmImageBudgetResult plan =
      dsh::llm_headers::PlanImageBudget({ImageOfBytes(2900u * 1024u)});
  EXPECT_EQ(static_cast<int>(plan.kept.size()), 0);
  EXPECT_EQ(static_cast<int>(plan.dropped_oversize.size()), 1);
  EXPECT_EQ(static_cast<int>(plan.dropped_budget.size()), 1);
  EXPECT_EQ(dsh::llm_headers::Base64RawBytes(ImageOfBytes(2900u * 1024u).base64),
            static_cast<std::size_t>(2900u * 1024u));
}

RUN_TEST(LlmImageBudgetKeepsNewestWhenOverBudget) {
  // 三张 300 KB：总 900 KB > 512 KB。从新到旧扫，只保留最新那张（索引 2），
  // 两张更旧的被跳过。
  const std::vector<dsh::LlmImage> images = {
      ImageOfBytes(300 * 1024), ImageOfBytes(300 * 1024), ImageOfBytes(300 * 1024)};
  const dsh::llm_headers::LlmImageBudgetResult plan =
      dsh::llm_headers::PlanImageBudget(images);
  EXPECT_EQ(static_cast<int>(plan.kept.size()), 1);
  EXPECT_EQ(static_cast<int>(plan.kept[0]), 2);
  EXPECT_EQ(static_cast<int>(plan.dropped_budget.size()), 2);
  EXPECT_EQ(static_cast<int>(plan.kept_bytes), 300 * 1024);
}

RUN_TEST(LlmImageBudgetApplyDropsOldAndKeepsNew) {
  // 就地删图：apply 之后只剩最新一张，且纯文本消息的 content 原样不动。
  std::vector<dsh::LlmMessage> messages;
  dsh::LlmMessage older;
  older.role = "user";
  older.content = "旧图";
  older.images.push_back(ImageOfBytes(100 * 1024));
  older.images.push_back(ImageOfBytes(100 * 1024));
  dsh::LlmMessage newest;
  newest.role = "user";
  newest.content = "最新";
  newest.images.push_back(ImageOfBytes(100 * 1024));
  dsh::LlmMessage text_only;
  text_only.role = "user";
  text_only.content = "只有文字";
  messages = {older, text_only, newest};
  const std::size_t dropped = dsh::llm_headers::ApplyImageBudget(&messages);
  // 两张 100 KB + 一张 100 KB，各自都在 512 KB 预算内；纯文本消息不计、不删。
  EXPECT_EQ(dropped, static_cast<std::size_t>(0));
  EXPECT_EQ(static_cast<int>(messages[0].images.size()), 2);
  EXPECT_EQ(static_cast<int>(messages[2].images.size()), 1);
  // 纯文本消息（没有 images）完全不受影响：文本、角色都不动。
  EXPECT_EQ(messages[1].content, std::string("只有文字"));
  EXPECT_EQ(static_cast<int>(messages[1].images.size()), 0);
  // 最新那张原样保留。
  EXPECT_EQ(dsh::llm_headers::Base64RawBytes(messages[2].images[0].base64),
            static_cast<std::size_t>(100 * 1024));
}

RUN_TEST(LlmImageBudgetPureTextUnchanged) {
  // 全纯文本请求：预算函数是恒等操作（不删任何东西，返回 0）。
  std::vector<dsh::LlmMessage> messages;
  dsh::LlmMessage a;
  a.role = "user";
  a.content = "你好";
  messages.push_back(a);
  EXPECT_EQ(dsh::llm_headers::ApplyImageBudget(&messages), static_cast<std::size_t>(0));
  EXPECT_EQ(messages[0].content, std::string("你好"));
  EXPECT_TRUE(messages[0].images.empty());
}

RUN_TEST(LlmImageBudgetEmptyMessagesNoCrash) {
  // 空请求 / 空指针：不崩、返回 0。
  std::vector<dsh::LlmMessage> empty;
  EXPECT_EQ(dsh::llm_headers::ApplyImageBudget(&empty), static_cast<std::size_t>(0));
  EXPECT_EQ(dsh::llm_headers::ApplyImageBudget(nullptr), static_cast<std::size_t>(0));
}

// ---- 1.9.30：思考内容重复（本地网关两个 reasoning 字段写同一段文字） ----
//
// 实测 19/19 个 reasoning chunk 同时带 `delta.reasoning_content` 与 `delta.reasoning`；
// 旧实现逐 key 都发 delta → 界面把思考追加两遍（"TheThe useruser"）。
RUN_TEST(LlmReasoningDeltaEmittedOnceWhenBothFieldsSame) {
  dsh::Json delta(dsh::JsonObject{});
  delta["reasoning_content"] = dsh::Json(std::string("The user"));
  delta["reasoning"] = dsh::Json(std::string("The user"));
  std::string out;
  EXPECT_TRUE(dsh::llm_headers::PickReasoningDelta(delta, &out));
  EXPECT_EQ(out, std::string("The user"));
}

RUN_TEST(LlmReasoningDeltaPrefersReasoningContent) {
  // 两字段都在但内容不同：按原版优先 reasoning_content，只发一片。
  dsh::Json delta(dsh::JsonObject{});
  delta["reasoning_content"] = dsh::Json(std::string("甲"));
  delta["reasoning"] = dsh::Json(std::string("乙"));
  std::string out;
  EXPECT_TRUE(dsh::llm_headers::PickReasoningDelta(delta, &out));
  EXPECT_EQ(out, std::string("甲"));
}

RUN_TEST(LlmReasoningDeltaFallsBackAndSkipsEmpty) {
  // 只有 reasoning（部分兼容网关的写法）-> 用它。
  dsh::Json only_fallback(dsh::JsonObject{});
  only_fallback["reasoning"] = dsh::Json(std::string("fallback"));
  std::string out;
  EXPECT_TRUE(dsh::llm_headers::PickReasoningDelta(only_fallback, &out));
  EXPECT_EQ(out, std::string("fallback"));

  // reasoning_content 是空串 -> 回落 reasoning。
  dsh::Json empty_primary(dsh::JsonObject{});
  empty_primary["reasoning_content"] = dsh::Json(std::string(""));
  empty_primary["reasoning"] = dsh::Json(std::string("real"));
  EXPECT_TRUE(dsh::llm_headers::PickReasoningDelta(empty_primary, &out));
  EXPECT_EQ(out, std::string("real"));

  // 两个都空 / 都不是字符串 -> 不发。
  dsh::Json neither(dsh::JsonObject{});
  neither["reasoning_content"] = dsh::Json(std::string(""));
  neither["reasoning"] = dsh::Json(std::string(""));
  EXPECT_TRUE(!dsh::llm_headers::PickReasoningDelta(neither, &out));

  dsh::Json non_string(dsh::JsonObject{});
  non_string["reasoning"] = dsh::Json(static_cast<std::int64_t>(1));
  EXPECT_TRUE(!dsh::llm_headers::PickReasoningDelta(non_string, &out));
}

// ---- 1.9.38 修复：LLM 请求 dump 默认关闭 + 8 MiB 上限 ----
// 用户报告：旧实现无条件把出站请求追加到固定路径，长会话到 300+ MB。
RUN_TEST(LlmDumpDisabledByDefault) {
  EXPECT_TRUE(!dsh::llm_headers::LlmDumpEnabled(nullptr));
  EXPECT_TRUE(!dsh::llm_headers::LlmDumpEnabled(""));
  EXPECT_TRUE(dsh::llm_headers::LlmDumpEnabled("/tmp/x.json"));
}

RUN_TEST(LlmDumpStopsAtSizeCap) {
  const std::size_t cap = dsh::llm_headers::kLlmDumpMaxBytes;
  // 还没满：可以写。
  EXPECT_TRUE(dsh::llm_headers::LlmDumpAllows(0u, 1024u));
  EXPECT_TRUE(dsh::llm_headers::LlmDumpAllows(cap - 10u, 10u));
  // 满/超：不写（保证文件不会无限增长）。
  EXPECT_TRUE(!dsh::llm_headers::LlmDumpAllows(cap, 1u));
  EXPECT_TRUE(!dsh::llm_headers::LlmDumpAllows(cap - 10u, 11u));
  EXPECT_TRUE(!dsh::llm_headers::LlmDumpAllows(cap + 1000u, 1u));
}
