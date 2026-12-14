/**
 * 本地 defineTool（照 G:/deepseek harness/dsh-image-gen/tool-def.js 的形状拷贝） —— 与宿主 @deepseek-ai/dsh-tools 的 defineTool 等价的最小实现。
 * 内联后插件零运行时依赖，不受 app.asar 安装布局影响。
 */

const VALUE_KEYS = ['type', 'description', 'title', 'default', 'examples', 'enum', 'const', 'additionalProperties']

function compileValue(spec) {
	if (!spec || typeof spec !== 'object') throw new TypeError('schema 节点必须是对象')
	const out = {}
	for (const key of VALUE_KEYS) {
		if (spec[key] !== undefined) out[key] = spec[key]
	}
	if (spec.items !== undefined) out.items = compileValue(spec.items)
	if (spec.oneOf !== undefined) {
		if (!Array.isArray(spec.oneOf) || spec.oneOf.length === 0) throw new TypeError('oneOf 必须是非空数组')
		out.oneOf = spec.oneOf.map(compileValue)
	}
	if (spec.properties !== undefined) {
		const compiled = compileProperties(spec.properties)
		out.properties = compiled.properties
		if (compiled.required) out.required = compiled.required
	}
	if (Array.isArray(spec.required) && spec.properties === undefined) out.required = spec.required.slice()
	return out
}

function compileProperties(spec) {
	if (!spec || typeof spec !== 'object' || Array.isArray(spec)) throw new TypeError('parameters 必须是对象')
	const properties = {}
	const required = []
	for (const [name, value] of Object.entries(spec)) {
		properties[name] = compileValue(value)
		if (value && value.required === true) required.push(name)
	}
	return { properties, required }
}

export function defineTool(options) {
	if (!options || typeof options !== 'object') throw new TypeError('defineTool 需要对象')
	if (typeof options.name !== 'string' || !options.name) throw new TypeError('defineTool 需要 name')
	if (typeof options.execute !== 'function') throw new TypeError(`defineTool(${options.name}) 需要 execute`)
	const output = options.output
	if (!output || typeof output !== 'object' || typeof output.render !== 'function') {
		throw new TypeError(`defineTool(${options.name}) 需要 output { schema, render }`)
	}
	if (options.timeoutMs !== undefined && (!Number.isFinite(options.timeoutMs) || options.timeoutMs <= 0)) {
		throw new TypeError(`defineTool(${options.name}) timeoutMs 必须是正数`)
	}
	const compiled = compileProperties(options.parameters ?? {})
	const definition = {
		name: options.name,
		description: options.description ?? '',
		parameters: {
			type: 'object',
			properties: compiled.properties,
			...(compiled.required.length ? { required: compiled.required } : {}),
		},
		output: { schema: compileValue(output.schema), render: output.render },
		async execute(args, exec) {
			return options.execute(args ?? {}, exec)
		},
	}
	if (options.timeoutMs !== undefined) definition.timeoutMs = options.timeoutMs
	if (typeof options.isConcurrencySafe === 'function') definition.isConcurrencySafe = options.isConcurrencySafe
	return definition
}

export default defineTool
