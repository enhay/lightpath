import { createHash } from 'node:crypto'
import { readFileSync } from 'node:fs'

const { CLOUDFLARE_ACCOUNT_ID: account, CLOUDFLARE_API_TOKEN: token } = process.env
if (!/^[a-f0-9]{32}$/.test(account) || !token) throw new Error('请配置 Cloudflare Account ID 和 API Token')
const base = 'https://api.cloudflare.com/client/v4/accounts/' + account + '/workers'
const worker = '/scripts/lessfinder'

async function request(path, options = {}, bearer = token) {
    const headers = { Authorization: 'Bearer ' + bearer }
    if (typeof options.body === 'string') headers['Content-Type'] = 'application/json'
    const response = await fetch(base + path, { ...options, headers, redirect: 'error' })
    const { success, errors, result } = await response.json()
    if (!response.ok || !success) throw new Error(path + ' HTTP ' + response.status + ' ' + JSON.stringify(errors))
    return result
}

const { deployments } = await request(worker + '/deployments')
const current = deployments[0].versions
if (current.length !== 1 || current[0].percentage !== 100) throw new Error('当前存在分流部署，请先确认版本')
const previous = current[0].version_id
const { resources } = await request(worker + '/versions/' + previous)
if (!resources.script_runtime.assets?.serve_directly || resources.script.etag || resources.bindings.length) {
    throw new Error('线上 Worker 已不是纯静态站点，停止覆盖')
}
console.log('部署前版本', previous)

// Only these public assets belong in the Worker. Each upload replaces the entire manifest.
const ASSETS = [
    'index.html',
    'en.html',
    'icon.png',
    'favicon.svg',
    'og-zh.png',
    'og-en.png',
    'robots.txt',
    'sitemap.xml',
    'llms.txt',
    'llms-full.txt',
]
// 0.1.9 predates in-app updates. A later full-manifest upload must retain both
// signed feeds, including when only the website copy changed.
for (const [page, feed] of [['index.html', 'appcast-zh.xml'], ['en.html', 'appcast.xml']]) {
    const html = readFileSync(new URL('../site/' + page, import.meta.url), 'utf8')
    const version = html.match(/"softwareVersion"\s*:\s*"(\d+\.\d+\.\d+)"/)?.[1]
    const url = html.match(/"downloadUrl"\s*:\s*"(https:\/\/[^"]+)"/)?.[1]
    if (!version || !url) throw new Error('请检查网页里的版本与下载地址 ' + page)
    if (version === '0.1.9') continue
    const xml = readFileSync(new URL('../site/' + feed, import.meta.url), 'utf8')
    if (!xml.includes('<!-- sparkle-signatures:') || !xml.includes('<sparkle:bundleIdentifier>dev.zhaohua.lightpath</sparkle:bundleIdentifier>') ||
        !xml.includes('<sparkle:shortVersionString>' + version + '</sparkle:shortVersionString>') ||
        !xml.includes('<enclosure url="' + url + '"')) throw new Error('更新清单与官网不匹配 ' + feed)
    ASSETS.push(feed)
}
const CONTENT_TYPES = {
    html: 'text/html;charset=utf-8',
    png: 'image/png',
    svg: 'image/svg+xml;charset=utf-8',
    txt: 'text/plain;charset=utf-8',
    xml: 'application/xml;charset=utf-8',
}
const manifest = {}
const files = new Map()
for (const name of ASSETS) {
    const data = readFileSync(new URL('../site/' + name, import.meta.url))
    const extension = name.split('.').pop()
    const type = CONTENT_TYPES[extension]
    if (!type) throw new Error('未配置静态资源 MIME 类型：' + name)
    const content = data.toString('base64')
    const hash = createHash('sha256').update(content + extension).digest('hex').slice(0, 32)
    manifest['/' + name] = { hash, size: data.length }
    files.set(hash, new Blob([content], { type }))
}

const session = await request(worker + '/assets-upload-session', {
    method: 'POST', body: JSON.stringify({ manifest })
})
let completion = session.buckets.length ? null : session.jwt
for (const bucket of session.buckets) {
    const body = new FormData()
    for (const hash of bucket) body.set(hash, files.get(hash), hash)
    const upload = await request('/assets/upload?base64=true', { method: 'POST', body }, session.jwt)
    if (upload?.jwt) completion = upload.jwt
}
if (!completion) throw new Error('静态文件上传未完成')
const customHeaders = readFileSync(new URL('../site/_headers', import.meta.url), 'utf8')
const body = new FormData()
body.set('metadata', JSON.stringify({
    compatibility_date: resources.script_runtime.compatibility_date,
    assets: { jwt: completion, config: { _headers: customHeaders } }
}))
await request(worker, { method: 'PUT', body })
console.log('当前部署', (await request(worker + '/deployments')).deployments[0].versions)
