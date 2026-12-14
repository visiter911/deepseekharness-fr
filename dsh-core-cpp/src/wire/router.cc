// SPDX-License-Identifier: Apache-2.0
#include "dsh/wire/router.h"

#include <utility>

namespace dsh {
namespace {

Json MakeEmptyObject() { return Json(JsonObject()); }

/// 只有 type/rpcId 的信封骨架：所有成功与失败路径共用，保证字段与顺序一致。
Json MakeResponseSkeleton(std::string rpc_id) {
  Json response = MakeEmptyObject();
  response["type"] = Json(std::string("server-response"));
  response["rpcId"] = Json(std::move(rpc_id));
  return response;
}

/// 按 §2 表校验 args 形状，成功时剥壳。
/// @param out 指向交给处理函数的对象；指向 args 本身或其成员，不复制。
Status UnwrapArgs(const Json& args, ArgsShape shape, const Json** out) {
  *out = nullptr;

  if (shape == ArgsShape::kAny) {
    *out = &args;
    return Status();
  }
  if (!args.is_object()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "\"args\" must be an object");
  }

  if (shape == ArgsShape::kFlat) {
    // 扁平端点用 exactKeys 校验：出现包装键说明客户端把形状写错了，
    // 报错比静默忽略更容易定位（原版实测就是 unexpected "request"）。
    for (const char* wrapper : {"request", "_request"}) {
      if (args.find(wrapper) != nullptr) {
        return Status::Error(ErrorCode::kArgumentsInvalid,
                             std::string("unexpected \"") + wrapper + "\"");
      }
    }
    *out = &args;
    return Status();
  }

  const char* want = (shape == ArgsShape::kRequest) ? "request" : "_request";
  const char* other = (shape == ArgsShape::kRequest) ? "_request" : "request";
  const Json* wrapped = args.find(want);
  if (wrapped == nullptr) {
    // 实测的报错是 "missing \"request\"; unexpected \"path\"" 这种形式：
    // 一次把缺失的包装键和多余的实参键都报出来，客户端少跑一轮试探。
    // 该分支不会产生 JSON 输出，只用于人读与测试断言，故直接拼字符串。
    std::string message = std::string("missing \"") + want + "\"";
    for (const auto& kv : args.object()) {
      if (kv.first != other) {
        message += std::string("; unexpected \"") + kv.first + "\"";
      }
    }
    if (args.find(other) != nullptr) {
      message += std::string("; unexpected \"") + other + "\"";
    }
    return Status::Error(ErrorCode::kArgumentsInvalid, std::move(message));
  }
  if (!wrapped->is_object()) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         std::string("\"") + want + "\" must be an object");
  }
  // 原版装饰器只接受单个被包装参数，外层多出的键同样视为形状错误。
  for (const auto& kv : args.object()) {
    if (kv.first != want) {
      return Status::Error(ErrorCode::kArgumentsInvalid,
                           std::string("unexpected \"") + kv.first + "\"");
    }
  }
  *out = wrapped;
  return Status();
}

void FillError(Json* out, std::string rpc_id, const Status& error) {
  Json error_object = MakeEmptyObject();
  error_object["code"] = Json(std::string(ErrorCodeName(error.code())));
  error_object["message"] = Json(error.message());
  if (!error.details().empty()) {
    // Status::details 的约定是 JSON 文本；解析失败就退化成字符串，
    // 宁可形状差一点，也不把 details 里的信息丢掉。
    Json parsed;
    const Status parse_status = Json::Parse(error.details(), &parsed);
    error_object["details"] =
        parse_status.ok() ? std::move(parsed) : Json(error.details());
  }
  Json result = MakeEmptyObject();
  result["ok"] = Json(false);
  result["error"] = std::move(error_object);

  Json response = MakeResponseSkeleton(std::move(rpc_id));
  response["result"] = std::move(result);
  *out = std::move(response);
}

void FillValue(Json* out, std::string rpc_id, Json value) {
  Json result = MakeEmptyObject();
  result["ok"] = Json(true);
  result["value"] = std::move(value);

  Json response = MakeResponseSkeleton(std::move(rpc_id));
  response["result"] = std::move(result);
  *out = std::move(response);
}

}  // namespace

void Router::Register(std::string endpoint, Handler fn, void* user,
                      ArgsShape shape) {
  // Register 没有返回值，没法报错。这里直接丢弃非法注册，
  // 随后调用 Dispatch 会得到 kNotFound，比悄悄注册一个调不动的端点更容易暴露。
  if (endpoint.empty() || fn == nullptr) return;
  // 同一端点重复注册按「后者覆盖」处理：启动期由模块装配顺序决定，覆盖便于测试替换实现。
  endpoints_.insert_or_assign(std::move(endpoint), Entry{fn, user, shape});
}

bool Router::Contains(std::string_view endpoint) const {
  return endpoints_.find(endpoint) != endpoints_.end();
}

Status Router::Dispatch(const Json& request_envelope,
                        Json* response_envelope) const {
  if (response_envelope == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal,
                         "response envelope must not be null");
  }

  // rpcId 必须先抽出来：客户端只靠它配对响应，所以后面任何失败路径都要能回传它。
  const Json* raw_rpc_id =
      request_envelope.is_object() ? request_envelope.find("rpcId") : nullptr;
  std::string rpc_id;
  if (raw_rpc_id != nullptr && raw_rpc_id->is_string()) {
    rpc_id = raw_rpc_id->as_string();
  }

  if (!request_envelope.is_object()) {
    const Status st = Status::Error(ErrorCode::kArgumentsInvalid,
                                    "request envelope must be an object");
    FillError(response_envelope, std::move(rpc_id), st);
    return st;
  }
  if (raw_rpc_id == nullptr || !raw_rpc_id->is_string()) {
    const Status st = Status::Error(
        ErrorCode::kArgumentsInvalid,
        raw_rpc_id == nullptr ? "missing \"rpcId\"" : "\"rpcId\" must be a string");
    FillError(response_envelope, std::move(rpc_id), st);
    return st;
  }

  // type 缺失可以容忍（便于手搓请求做联调），但值写错说明客户端走了别的协议版本。
  const Json* type = request_envelope.find("type");
  if (type != nullptr &&
      (!type->is_string() || type->as_string() != "client-request")) {
    const Status st =
        Status::Error(ErrorCode::kArgumentsInvalid, "unexpected \"type\"");
    FillError(response_envelope, std::move(rpc_id), st);
    return st;
  }

  const Json* method = request_envelope.find("method");
  if (method == nullptr || !method->is_string() || method->as_string().empty()) {
    const Status st = Status::Error(
        ErrorCode::kArgumentsInvalid,
        method == nullptr ? "missing \"method\"" : "\"method\" must be a non-empty string");
    FillError(response_envelope, std::move(rpc_id), st);
    return st;
  }

  // 局部空对象保证「无 args」也走同一条校验路径，从而得到 missing "request"/"_request"，
  // 而不是另造一句和原版不一样的报错。
  const Json owned_args = MakeEmptyObject();
  const Json* raw_args = &owned_args;
  const Json* payload = request_envelope.find("payload");
  if (payload != nullptr) {
    if (!payload->is_object()) {
      const Status st =
          Status::Error(ErrorCode::kArgumentsInvalid, "\"payload\" must be an object");
      FillError(response_envelope, std::move(rpc_id), st);
      return st;
    }
    const Json* args = payload->find("args");
    if (args != nullptr) raw_args = args;
  }

  const auto it = endpoints_.find(method->as_string());
  if (it == endpoints_.end()) {
    const Status st =
        Status::Error(ErrorCode::kNotFound,
                      "endpoint \"" + method->as_string() + "\" not found");
    FillError(response_envelope, std::move(rpc_id), st);
    return st;
  }

  // 门禁：端点已注册但当前被禁用时，回一个与「未实现」区分得开的错误。
  // 客户端据此把该能力显示为「已禁用」而不是「缺失」。
  if (gate_ && !gate_(it->first)) {
    const Status st =
        Status::Error(ErrorCode::kUnsupported,
                      "endpoint \"" + it->first + "\" is disabled");
    FillError(response_envelope, std::move(rpc_id), st);
    return st;
  }

  const Json* handler_args = nullptr;
  const Status shape_status = UnwrapArgs(*raw_args, it->second.shape, &handler_args);
  if (!shape_status.ok()) {
    FillError(response_envelope, std::move(rpc_id), shape_status);
    return shape_status;
  }

  Json value;
  const Status handler_status =
      it->second.fn(*handler_args, &value, it->second.user);
  if (!handler_status.ok()) {
    FillError(response_envelope, std::move(rpc_id), handler_status);
    return handler_status;
  }

  FillValue(response_envelope, std::move(rpc_id), std::move(value));
  return Status();
}

}  // namespace dsh
