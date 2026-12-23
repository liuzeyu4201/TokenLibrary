# 家庭图书馆的存储模型

书架管理的是书和目录。服务器用稳定的 ID 找到原件，每台设备自行决定下载哪些文件。改书名、挪动目录或更换存储介质都可以沿用同一套 ID。

## 一本书从导入到备份

```mermaid
flowchart TB
  Phone["iPhone · 目录与按需下载"] <-->|局域网同步| Service["家庭服务器 · 书库 ID"]
  Host["同机 Mac · 目录与按需下载"] <-->|本机接口| Service
  Mac["其他 Mac · 完整同步"] <-->|局域网同步| Service
  Service --> Catalog["PostgreSQL · 目录、书目、笔记、修订、批注"]
  Service --> Originals["原件接口 · 当前使用 Mac 磁盘"]
  Catalog --> Snapshot["同一恢复点 · 数据库与所引用文件"]
  Originals --> Snapshot
  Snapshot --> A["备份盘 A"]
  Snapshot --> B["备份盘 B"]
  Snapshot -. 后续适配 .-> Cloud["OSS 或云盘"]
```

写入先保存在设备的工作区和提交队列。服务器确认后，其他设备才可同步，下一次成功快照才可包含这次修改。未提交的草稿、离线队列、仅存在于「这台设备」的资料，以及服务器部署凭据都不在书库备份中。

| 数据 | 如何识别 | 更换介质时应保留什么 |
| --- | --- | --- |
| 家庭书库 | `libraryId` | 书库身份。恢复时换发 `epoch`，防止旧提交自动重放 |
| 文件夹、笔记、PDF | `objectId` 和 `parentId` | 名称、排序、书目、阅读记录、笔记和修订由数据库维护 |
| 不可变文件 | `libraryId + blobId` | 原始字节、大小、类型和 SHA-256。PDF 通过 `pdfBlobId` 引用，图片等附件通过 `assets[]` 引用 |
| 设备副本 | 服务器地址、书库 ID、文件 ID | 本地路径只对当前工作区有效。已下载可离线使用，按需模式不会清空已有文件 |
| 恢复点 | `libraryId + backupId` | 原始快照时间、期限、数据库导出、文件清单和校验值 |
| 备份位置 | 目标名和 `backupId` | 同一快照可独立验证和恢复。复制到另一块盘不产生新的恢复点，期限不顺延 |

例如一本书从「设计」移到「建筑」，只修改目录关系。替换 PDF 时，书的 ID 不变，新原件有新的文件 ID。旧批注、历史修订仍可引用旧原件。只复制 PDF 目录会丢失书架和笔记。

## 三端共用的原件描述

[Swift 定义](../../clients/LibraryCore/Sources/LibraryCore/Storage.swift)和 [Go 定义](../../server/internal/storage/blob.go)用[同一份样例](../../tests/fixtures/storage-blob-v1.json)做兼容性测试。

```json
{
  "version": 1,
  "libraryId": "b76b800b-1662-4bb1-a059-d11a2d442654",
  "blobId": "a7c46d46-4bc0-431c-bd7a-b39d54eeb940",
  "sha256": "eebbf6457e46a7f63acdf9b97390f790ba443d60cfa44b607da7e5c40aa1cc1d",
  "size": 8,
  "mime": "application/pdf"
}
```

大小按字节记录，校验值对应完整文件。服务器在原件下载响应中用 `X-TokenLibrary-Blob` 传递 Base64 编码的 JSON。分段请求仍收到完整文件的描述。客户端核对书库、文件、大小及摘要，下载完成后再校验字节，成功才发布本地副本。旧服务器仍可通过已有的摘要和范围响应下载。物理盘符、绝对路径、云端密钥不会进入此描述。

| 位置 | 当前路径或约定 |
| --- | --- |
| 服务器磁盘 | `DATA_ROOT/files/objects/<文件 ID 前两位>/<文件 ID>` |
| Mac / iPhone 同步工作区 | `Application Support/TokenLibrary/Libraries/<服务器地址与书库 ID 的摘要>/` 下的 `library.sqlite` 和 `media/` |
| 设备独立工作区 | `Application Support/TokenLibrary/Local/`。旧版数据库仍可按原位置打开 |
| 主备份 | `BACKUP_ROOT/<备份 ID>/` |
| 额外备份 | `<目标目录>/v1/libraries/<书库 ID>/backups/<备份 ID>/` |
| 预留的远端原件键 | `v1/libraries/<书库 ID>/files/<文件 ID 前两位>/<文件 ID>` |

家庭版根据绑定的家庭服务地址和本机回环连接识别服务器 Mac。它和 iPhone 默认按需取回 PDF 和附件，其他 Mac 仍完整同步。设置页可查看当前模式。按需模式会保留打开过的文件，仍可能占用第二份空间。完整书目可搜索，PDF 正文范围取决于本机已有的文本索引。客户端不会直接写入服务器磁盘。

## 以后接入 OSS 或云盘

- **存原件**　通过 [Originals](../../server/internal/storage/originals.go) 实现发布、可定位读取和删除。使用书库隔离的对象键，保持 HTTP Range 下载能力。上传成功并确认字节一致后才允许数据库标记可用。
- **做备份**　通过 [snapshotTarget](../../server/internal/jobs/replicas.go) 消费已发布的快照。对象存储适配器应先传数据和清单，核对远端字节，再发布完成标识。恢复时先将完整快照取回到隔离目录，走相同的校验和恢复流程。
- **可挂载目录**　当前实现要求可靠的普通文件读写、持久化及同目录原子改名。网盘同步客户端只确认本地写入时，成功计数仅代表本机目录。远端完整性需要单独验证。
- **切换前**　先盘点并校验原件、联合备份和待提交队列。在隔离位置复制并逐一核对 ID、大小和摘要，验证抽样打开、批注和独立恢复，再决定是否切换。保留原位置以便回退。

目前落地的是本地磁盘原件和多目录备份。没有启用云端上传、原件迁移、自动删除设备缓存或公网入口。备份是完整明文快照，交给外部服务前须另行安排加密和恢复密钥保管。实际配置见[多目标备份和恢复](../operations/backup-restore.md#多目标备份)。
