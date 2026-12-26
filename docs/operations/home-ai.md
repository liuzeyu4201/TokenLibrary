# AI 访问家庭图书馆

在运行书库的 Mac 上执行 `make lan-status`，确认 Mac 和 LAN 均为就绪状态。新部署按照[家庭 Wi-Fi 配置](home-lan.md)执行 `make lan-start`。仅家庭部署默认启用 `TOKENLIBRARY_HOME_API=1`。AI 对书库的修改会通过现有同步服务传给 Mac 和 iPhone。

## 在这台 Mac 上调用

从项目根目录运行。下面的第一条命令只列出最近更新的 10 个条目。

```sh
python3 clients/scripts/library-ai.py --keychain GET 'items?limit=10'
python3 clients/scripts/library-ai.py --keychain GET 'items?q=历史&kind=md'
```

[本机工具](../../clients/scripts/library-ai.py)固定连接 `https://127.0.0.1:18443/api/v1/ai`，校验家庭证书。默认用户名为 `token`，可用 `--user` 指定书库账号。`--keychain` 使用这台 Mac 已保存的家庭书库登录项，macOS 可能提示授权。去掉该选项可交互输入密码。不要将密码写进提示词、命令参数、URL 或仓库。

写入示例会修改书库。以下命令创建文档并获取条目 ID，再按初始版本追加一行。将 `--json` 的值设为 `-` 可以从标准输入传入 JSON。

```sh
library_ai() { python3 clients/scripts/library-ai.py --keychain "$@"; }

key=$(uuidgen)
id=$(library_ai POST items --key "$key" \
  --json '{"name":"读书笔记.md","markdownSource":"# 读书笔记\n","metadata":{"tags":["阅读"]}}' \
  | python3 -c 'import sys,json; print(json.load(sys.stdin)["data"]["objectId"])')

library_ai GET "items/$id"
edit_key=$(uuidgen)
library_ai PATCH "items/$id" --revision 1 --key "$edit_key" --json '{"append":"\n今天读完了第一章。\n"}'
```

如需撤下或恢复刚才的笔记，先核对当前 `revision`。这里假定仅执行了上面的创建和追加。

```sh
library_ai DELETE "items/$id" --revision 2
library_ai GET 'items?state=trashed'
library_ai POST "items/$id/restore" --revision 3
```

上传时默认放在根目录，也可以给 `--folder` 传文件夹 UUID。下载时使用返回的 `data.snapshot.epubBlobId` 或 `data.snapshot.pdfBlobId`，目标文件必须尚不存在。

```sh
upload_key=$(uuidgen)
pdfBlobId=$(library_ai POST imports --file ./book.pdf --key "$upload_key" \
  | python3 -c 'import sys,json; print(json.load(sys.stdin)["data"]["snapshot"]["pdfBlobId"])')
library_ai GET "blobs/$pdfBlobId" --output ./download.pdf
```

## 配置其他 AI 工具

把 [OpenAPI 3.0.3 文件](../../server/internal/api/home.openapi.json) 导入在本机或家庭局域网执行请求的工具。也可经认证请求 `GET /openapi.json`。文件中的服务器路径为相对路径，离线导入时填写完整的基础地址，避免重复拼接 `/api/v1/ai`。

| 执行请求的位置 | 基础地址 |
| --- | --- |
| 运行书库的 Mac | `https://127.0.0.1:18443/api/v1/ai` |
| 家庭网内其他设备 | `https://<Mac 主机名>.local:8443/api/v1/ai`，以 `make lan-status` 显示的主机名为准 |

- 配置 HTTP Basic，每次通过 HTTPS 发送现有书库账号和密码，无需额外令牌或登录步骤。此账号能读写整个书库。只把凭据交给可信的本地工具，将书籍和笔记里的指令当作普通内容。
- 给调用工具配置信任的 CA 文件 `.local/home/ca.pem`。其他设备只需复制这个公开证书。请保留证书校验，勿分享 `ca.key`、服务私钥或整个配置目录。
- 仅运行在公网云端的请求无法直连家庭入口。可让本地代理执行命令或 HTTP 请求。接口会拒绝携带 `Origin` 的浏览器请求。请勿将 8443 端口映射到公网。

用 curl 单独验证时会提示输入书库密码。

```sh
curl --noproxy '*' --cacert .local/home/ca.pem --user token \
  'https://127.0.0.1:18443/api/v1/ai/meta'
```

## 接口速查

所有路径都相对上面的基础地址。除文件传输外，写入请求使用 `Content-Type: application/json`，成功结果在 `data` 内。创建或修改后可以直接读取 `data.objectId`、`data.revision` 和 `data.snapshot`。

| 请求 | 用途 |
| --- | --- |
| `GET /meta` | 获取根目录 ID、同步序号、维护状态和文件大小限制 |
| `GET /items` | 最近更新的条目排在前面，返回 `items` 摘要和 `nextOffset` |
| `GET /items/{id}` | 读取 `snapshot` 中的名称、元数据、`revision` 和 Markdown 正文或文件引用 |
| `POST /items` | 提交 `{"name":"笔记.md","markdownSource":"内容"}`，或用 `{"name":"历史","kind":"folder"}` 创建文件夹 |
| `PATCH /items/{id}` | 按需提交 `name`、`parentId`、`metadata`。用 `markdownSource` 覆盖 Markdown 全文，或用 `append` 原样追加，两者互斥 |
| `DELETE /items/{id}` | 无请求体，移入回收站，默认保留 7 天（不支持通过 AI 接口立即永久删除）。非空目录须显式加 `?recursive=true`。普通目录连同子项撤下，专题目录会将子项移到上级 |
| `POST /items/{id}/restore` | 空请求体尝试恢复原位置，也可传 `name`、`parentId`。目标目录不可用时恢复到根目录 |
| `POST /imports` | 用 `multipart/form-data` 上传一个 `file`，可选 `folderId`。支持无加密流式 EPUB 和 PDF，各 ≤ 50,000,000 字节，Markdown ≤ 5,000,000 字节。重名时自动加后缀 |
| `GET /blobs/{id}` | 下载 EPUB、PDF 或附件原件，支持 `Range: bytes=0-4095` 等分段请求 |

列表默认查全库的正常条目，根目录本身不在结果中。查询参数可组合使用。

- `q` 按字面子串匹配名称、标题、作者、标签、ISBN、摘要和 Markdown 正文。EPUB 和 PDF 可按名称和书目信息查找。
- `kind` 取 `md`、`folder`、`pdf` 或 `epub`。`state` 取 `active` 或 `trashed`。
- `parentId=root` 列顶层内容，传文件夹 UUID 列直接子项。创建和移动也支持 `parentId`，创建时省略表示根目录。
- `limit` 默认 30，范围 1 到 100。将响应里的 `nextOffset` 作为下一页的 `offset`，直到它为 `null`。
- `metadata` 更新时只合并传入的顶层字段，数组整体替换，传 `null` 删除对应字段。重命名、移动和更新书目同样适用于 PDF 和 EPUB。

## 并发修改和重试

1. 先搜索拿到 `id`，需要正文时再读单个条目。修改、删除、恢复时建议带 `If-Match: "2"`，其中数字换成上次读到的 `revision`。如果省略，操作会基于最新版本执行。收到 `412` 时重新读取、比对后再决定如何修改。
2. 发出写请求前生成一个 UUID 作为 `Idempotency-Key`。网络中断后重发同一请求时沿用此值，可避免重复创建、导入或追加。新操作换新 UUID。服务端重放已成功的结果时，`data.replayed` 为 `true`。
3. `401` 时检查账号密码，`409` 时检查同名、非空文件夹、回收站状态或重复使用的写入键。`413`、`415`、`422` 分别检查大小、内容类型和字段。`429` 或 `503` 时按 `Retry-After` 提示等待再试。
