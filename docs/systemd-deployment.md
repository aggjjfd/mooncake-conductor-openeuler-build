# Mooncake Conductor systemd 部署说明

适用系统：OpenEuler 22.03 LTS SP4（x86_64 / aarch64，glibc 2.34）。引擎版本固定为 vLLM 0.30.0 / vLLM-Ascend 0.30.0。部署形态：单机部署，一台机器上运行启用 Mooncake 的 vLLM-Ascend、`mooncake_master` 和 `mooncake_conductor`，机器之间不互相通信；`mooncake_conductor` 作为独立 sidecar 进程由 systemd 管理，不链接 Mooncake Store / Transfer Engine，不依赖 Docker。

## 1. 组件与端口

Conductor 只消费推理引擎和 Mooncake Store master 的 ZMQ KV 事件，对外提供 HTTP（MessagePack）和可选 RPC：

| 组件 | 进程 | 默认端口 | 方向与说明 |
| --- | --- | --- | --- |
| Conductor HTTP | `mooncake_conductor` | `13333/tcp` | 路由/网关查询、注册；仅 HTTP，不支持 TLS |
| Conductor RPC | `mooncake_conductor` | `13334/tcp` | C++/Python/Rust 客户端；不用可设 `rpc_server_port: 0` |
| vLLM-Ascend 事件 | `vllm serve` | PUB `5557+dp_rank`（8 卡为 5557..5564），ROUTER `5565+dp_rank`（5565..5572） | vLLM-Ascend 绑定，Conductor 主动连接 |
| Mooncake Store 事件 | `mooncake_master` | PUB `7557` | master 绑定，Conductor 主动连接；无 replay |

单机形态下所有组件通过回环地址 `127.0.0.1` 通信：publisher 绑定 `tcp://127.0.0.1:<port>`，Conductor 配置中的 `endpoint`、`replay_endpoint`、`engine_http_base_url` 也写 `127.0.0.1:<port>`，不能写 `tcp://0.0.0.0:...`。

vLLM 0.30.0 的 ZMQ publisher 会按 `data_parallel_rank` 自动把 `--kv-events-config` 里的端口偏移：实际端口 = 配置基准端口 + dp_rank。本机以 `--data-parallel-size 8` 单节点启动时，PUB 与 ROUTER 必须各留至少 8 个连续端口，且两段不能重叠：例如 `endpoint` 基准 `tcp://127.0.0.1:5557` → rank 0..7 用 5557..5564，`replay_endpoint` 基准 `tcp://127.0.0.1:5565` → rank 0..7 用 5565..5572。不要把 replay 基准写成 5558，否则 rank 1 的 replay 端口会和 rank 0 的 replay 重叠、rank 7 会撞到 PUB 端口。

Conductor 当前版本的 HTTP/RPC 服务监听所有网卡，没有 bind-address 配置项；单机不对外互联时，不要对外放行 13333/13334，依赖宿主机防火墙限制外部访问，路由/客户端在本机通过 `127.0.0.1:13333` 访问。

生命周期上三者相互独立：systemd unit 不 `Requires`/`BindsTo` vLLM-Ascend 或 Mooncake Store；重启或停止任意一方不会停掉其他进程，也不会阻断推理或存储请求。影响只在 Conductor 侧：其索引保存在内存中，重启后按后续 KV 事件重建；publisher 重启后需要重启 Conductor 才能干净地重新订阅。启动顺序上先起 vLLM-Ascend，再起 Conductor，确保启动时的 `/version` 探测成功。

## 2. 目录布局

包名与版本号示例中用 `<version>` 表示。项目根目录名固定包含应用名，与同机其他项目隔离；下文命令以 `/opt/mooncake-conductor` 为例，换部署根时同步修改 unit 中的绝对路径：

```text
/opt/mooncake-conductor/                            # 项目根，可换成其他部署根
├── mooncake-conductor-openeuler-22.03-sp4-<arch>-<version>.tar.zst
├── deploy/                                         # 解压目标，包内文件铺在此层
│   ├── mooncake_conductor
│   ├── *.so*                                       # 同目录随包运行时库，RPATH=$ORIGIN
│   ├── include/conductor/...
│   ├── conf/conductor_config.example.yaml
│   ├── conf/conductor_config.example.jsonc
│   ├── conductor.env.example
│   ├── mooncake-conductor.service
│   └── 部署说明-<version>.md
├── data/                                           # 运行期数据（本版本仅预留）
└── backups/                                        # 配置与数据备份
```

约束：

- `mooncake_conductor` 与所有 `.so` 必须在同一目录；不要单独挪动二进制或设置其他路径。二进制和随包 `.so` 已设置 `DT_RPATH=$ORIGIN`。
- `deploy/` 由 root 拥有，服务用户只读；用户配置 `deploy/conductor.env` 和 `deploy/conf/conductor_config.yaml` 不在发布包内，升级覆盖解压不会覆盖它们。
- 启动不访问互联网，只访问配置中的推理引擎 HTTP 地址做一次版本探测。

## 3. 首次部署

以下命令在 `deploy/` 内执行时，`../data`、`../backups` 均指项目根下目录。

1. 建立目录与固定 UID 用户（示例 UID/GID 1500，可换未占用值，但需全局统一）：

```bash
sudo groupadd -g 1500 mooncake-conductor
sudo useradd  -u 1500 -g 1500 -r -s /sbin/nologin -d /opt/mooncake-conductor mooncake-conductor
sudo install -d -m 0755 /opt/mooncake-conductor/{deploy,data,backups}
sudo chown -R 1500:1500 /opt/mooncake-conductor/data
```

2. 将发布包放到项目根并解压到 `deploy/`（去掉顶层封装目录）：

```bash
cd /opt/mooncake-conductor
zstd -dc mooncake-conductor-openeuler-22.03-sp4-<arch>-<version>.tar.zst \
  | tar -xf - --strip-components=1 -C deploy/
```

3. 安装 systemd unit：

```bash
sudo install -m 0644 deploy/mooncake-conductor.service \
  /etc/systemd/system/mooncake-conductor.service
```

4. 生成配置：复制模板后填写。systemd 的 `ExecStart` 等指令会对 `$VAR` 做展开，写在指令行内的字面 `$` 要写成 `$$`；本文件由 `EnvironmentFile=` 原样注入，本应用当前没有含 `$` 的配置项：

```bash
cd /opt/mooncake-conductor/deploy
cp conductor.env.example conductor.env
cp conf/conductor_config.example.yaml conf/conductor_config.yaml
# 编辑 conductor.env 与 conf/conductor_config.yaml
```

`conductor.env` 示例：

```dotenv
# 由 systemd EnvironmentFile 原样注入；ExecStart 指令行内联值中的字面 $ 需写成 $$
CONDUCTOR_CONFIG_PATH=/opt/mooncake-conductor/deploy/conf/conductor_config.yaml
CONDUCTOR_LOG_LEVEL=info
```

`conf/conductor_config.yaml` 示例（同机 vLLM-Ascend `--data-parallel-size 8` 与 Mooncake Store master 写入同一上下文）：

```yaml
http_server_port: 13333
# 不使用 RPC 客户端时设为 0，可少开一个端口
rpc_server_port: 13334
max_blocks_per_context: 200000

kvevent_instance:
  vllm-dp0:
    type: vLLM
    instance_id: "vllm-0"
    dp_rank: 0
    endpoint: "tcp://127.0.0.1:5557"
    replay_endpoint: "tcp://127.0.0.1:5565"
    # 8 个 rank 共用同一个 HTTP origin；Conductor 启动时请求 /version
    engine_http_base_url: "http://127.0.0.1:8000"
    modelname: "qwen2.5"
    lora_name: ""
    tenant_id: default
    block_size: 32
    hash_profile:
      strategy: vllm_v1
      algorithm: sha256
      python_hash_seed: "vllm-none-hash"
      index_projection: low64_be

  vllm-dp1:
    type: vLLM
    instance_id: "vllm-0"
    dp_rank: 1
    endpoint: "tcp://127.0.0.1:5558"
    replay_endpoint: "tcp://127.0.0.1:5566"
    # 8 个 rank 共用同一个 HTTP origin；Conductor 启动时请求 /version
    engine_http_base_url: "http://127.0.0.1:8000"
    modelname: "qwen2.5"
    lora_name: ""
    tenant_id: default
    block_size: 32
    hash_profile:
      strategy: vllm_v1
      algorithm: sha256
      python_hash_seed: "vllm-none-hash"
      index_projection: low64_be

  vllm-dp2:
    type: vLLM
    instance_id: "vllm-0"
    dp_rank: 2
    endpoint: "tcp://127.0.0.1:5559"
    replay_endpoint: "tcp://127.0.0.1:5567"
    # 8 个 rank 共用同一个 HTTP origin；Conductor 启动时请求 /version
    engine_http_base_url: "http://127.0.0.1:8000"
    modelname: "qwen2.5"
    lora_name: ""
    tenant_id: default
    block_size: 32
    hash_profile:
      strategy: vllm_v1
      algorithm: sha256
      python_hash_seed: "vllm-none-hash"
      index_projection: low64_be

  vllm-dp3:
    type: vLLM
    instance_id: "vllm-0"
    dp_rank: 3
    endpoint: "tcp://127.0.0.1:5560"
    replay_endpoint: "tcp://127.0.0.1:5568"
    # 8 个 rank 共用同一个 HTTP origin；Conductor 启动时请求 /version
    engine_http_base_url: "http://127.0.0.1:8000"
    modelname: "qwen2.5"
    lora_name: ""
    tenant_id: default
    block_size: 32
    hash_profile:
      strategy: vllm_v1
      algorithm: sha256
      python_hash_seed: "vllm-none-hash"
      index_projection: low64_be

  vllm-dp4:
    type: vLLM
    instance_id: "vllm-0"
    dp_rank: 4
    endpoint: "tcp://127.0.0.1:5561"
    replay_endpoint: "tcp://127.0.0.1:5569"
    # 8 个 rank 共用同一个 HTTP origin；Conductor 启动时请求 /version
    engine_http_base_url: "http://127.0.0.1:8000"
    modelname: "qwen2.5"
    lora_name: ""
    tenant_id: default
    block_size: 32
    hash_profile:
      strategy: vllm_v1
      algorithm: sha256
      python_hash_seed: "vllm-none-hash"
      index_projection: low64_be

  vllm-dp5:
    type: vLLM
    instance_id: "vllm-0"
    dp_rank: 5
    endpoint: "tcp://127.0.0.1:5562"
    replay_endpoint: "tcp://127.0.0.1:5570"
    # 8 个 rank 共用同一个 HTTP origin；Conductor 启动时请求 /version
    engine_http_base_url: "http://127.0.0.1:8000"
    modelname: "qwen2.5"
    lora_name: ""
    tenant_id: default
    block_size: 32
    hash_profile:
      strategy: vllm_v1
      algorithm: sha256
      python_hash_seed: "vllm-none-hash"
      index_projection: low64_be

  vllm-dp6:
    type: vLLM
    instance_id: "vllm-0"
    dp_rank: 6
    endpoint: "tcp://127.0.0.1:5563"
    replay_endpoint: "tcp://127.0.0.1:5571"
    # 8 个 rank 共用同一个 HTTP origin；Conductor 启动时请求 /version
    engine_http_base_url: "http://127.0.0.1:8000"
    modelname: "qwen2.5"
    lora_name: ""
    tenant_id: default
    block_size: 32
    hash_profile:
      strategy: vllm_v1
      algorithm: sha256
      python_hash_seed: "vllm-none-hash"
      index_projection: low64_be

  vllm-dp7:
    type: vLLM
    instance_id: "vllm-0"
    dp_rank: 7
    endpoint: "tcp://127.0.0.1:5564"
    replay_endpoint: "tcp://127.0.0.1:5572"
    # 8 个 rank 共用同一个 HTTP origin；Conductor 启动时请求 /version
    engine_http_base_url: "http://127.0.0.1:8000"
    modelname: "qwen2.5"
    lora_name: ""
    tenant_id: default
    block_size: 32
    hash_profile:
      strategy: vllm_v1
      algorithm: sha256
      python_hash_seed: "vllm-none-hash"
      index_projection: low64_be

  mooncake-master:
    type: Mooncake
    endpoint: "tcp://127.0.0.1:7557"
    # Mooncake 条目不要写 engine_http_base_url
    modelname: "qwen2.5"
    lora_name: ""
    tenant_id: default
    block_size: 32
    dp_rank: 0
    hash_profile:
      strategy: vllm_v1
      algorithm: sha256
      python_hash_seed: "vllm-none-hash"
      index_projection: low64_be

关键约束：

- `block_size` 必须等于 vLLM 实际生效的 `--block-size`，并同步等于 Mooncake master 的 `kv_events_block_size`；`modelname`、`lora_name`、`tenant_id`、`block_size`、`hash_profile` 相同的条目属于同一上下文，必须完全一致。示例中的 `32` 不是通用值：vLLM-Ascend 0.30.0 的 DeepSeek-V4-Flash 文档说明块大小默认是 `128`，启用实验性 4k 前缀缓存命中支持时改为 `32`（开启 prefix caching 的单机示例也使用 `32`）；以引擎实际启动参数为准。`16` 不是该模型的推荐值。
- `python_hash_seed` 必须与 vLLM 进程实际的 `PYTHONHASHSEED` 一致。vLLM 0.30.0 在默认 `sha256` 算法且未设置 `PYTHONHASHSEED` 时，种子固定为 `"vllm-none-hash"`，所以推荐保持不设置 `PYTHONHASHSEED`、Conductor 写 `"vllm-none-hash"`；若现有 unit 已显式设置，则 Conductor 填对应的十进制字符串。不要使用 `xxhash` / `xxhash_cbor`：Conductor 不支持，且未设置种子时它们是每进程随机种子。
- `algorithm`：当前固定的 vLLM / vLLM-Ascend 0.30.0 默认是 `sha256`（pickle）；只有在引擎启动参数显式加了 `--prefix-caching-hash-algo sha256_cbor` 时才改为 `sha256_cbor`。必须与引擎实际启动参数一致，不能在同一上下文混用。
- 整数型字段在 YAML 中写不带引号的数字；`python_hash_seed` 必须加引号以保留字符串。

5. 启动并设开机自启（不使用 Docker 时无需 `systemctl enable docker`）：

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now mooncake-conductor.service
```

6. 防火墙：单机不对外互联，不对外放行 13333/13334（本机回环访问不受影响）：

```bash
sudo firewall-cmd --list-ports
# 确认输出中没有 13333/tcp、13334/tcp；不要执行 --add-port 暴露它们
```

7. 验证：

```bash
systemctl status mooncake-conductor --no-pager
journalctl -u mooncake-conductor -n 100 --no-pager
ss -lntp | grep -E '13333|13334'
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:13333/services
```

`/services` 返回 `200` 表示 HTTP 服务正常；响应体是 MessagePack，路由端按 MessagePack 解码。日志应出现 `Manager is running`，且已注册的 vLLM/Mooncake 服务没有 `event source marked stale` 报错。

## 4. 调整 vLLM-Ascend 启动配置

vLLM-Ascend 与 vLLM 使用同一套 `--kv-events-config` 开关，Conductor 侧类型仍写 `type: vLLM`。

在 vLLM-Ascend 的 systemd unit（或它引用的 EnvironmentFile）中：

1. 哈希种子：vLLM 0.30.0 默认 `sha256` 且未设置 `PYTHONHASHSEED` 时，种子固定为 `"vllm-none-hash"`，无需额外设置；如果现有 unit 已设置 `PYTHONHASHSEED`，所有共享同一上下文的引擎必须相同，并同步写入 Conductor 的 `python_hash_seed`。

2. 启动参数加入 KV 事件发布、前缀缓存和显式 block size，例如：

```bash
vllm serve <model-path> \
  --host 127.0.0.1 --port 8000 \
  --data-parallel-size 8 \
  --block-size 32 \
  --enable-prefix-caching \
  --kv-events-config '{"enable_kv_cache_events":true,"publisher":"zmq","endpoint":"tcp://127.0.0.1:5557","replay_endpoint":"tcp://127.0.0.1:5565","topic":"kv-events"}'
```

3. 用 `systemctl edit vllm-ascend.service` 修改已有 unit 时，追加 `ExecStart=` 后必须重写完整启动命令（systemd 的规则）：

```ini
[Service]
ExecStart=
ExecStart=/usr/local/bin/vllm serve <model-path> --host 127.0.0.1 --port 8000 \
  --data-parallel-size 8 \
  --block-size 32 --enable-prefix-caching \
  --kv-events-config '{"enable_kv_cache_events":true,"publisher":"zmq","endpoint":"tcp://127.0.0.1:5557","replay_endpoint":"tcp://127.0.0.1:5565","topic":"kv-events"}'
Restart=always
```

若原 unit 通过包装脚本启动，把上述环境变量和参数加进包装脚本，避免覆盖原命令。

注意事项：

- `--data-parallel-size 8` 时，vLLM 自己按 `dp_rank` 偏移端口：配置 `endpoint: "tcp://127.0.0.1:5557"` 会让 rank 0..7 分别监听 5557..5564；配置 `replay_endpoint: "tcp://127.0.0.1:5565"` 会让 rank 0..7 分别监听 5565..5572。Conductor 的 8 个条目必须逐个写偏移后的实际端口（见第 3 节配置示例），`dp_rank` 与之一一对应。若同机还有第二个 vLLM-Ascend 实例，为它另外分配两段不冲突的 8 端口区间。
- DP=8 的 8 个 `vllm-dp*` 条目使用同一个 `instance_id: "vllm-0"`，差异只在 `dp_rank`、`endpoint`、`replay_endpoint`；这样查询结果按一个实例聚合，同时保留每个 rank 的 `dp` 命中明细。条目键名必须唯一。单个 `vllm serve --data-parallel-size 8` 只有一个 HTTP 端口，8 个条目的 `engine_http_base_url` 都填同一个 origin。
- `engine_http_base_url` 填 vLLM-Ascend 的 HTTP 服务 origin（本机为 `http://127.0.0.1:8000`，不是 ZMQ 地址），Conductor 启动时用它探测 `/version`；探测失败不会重试，会按兼容版本 `0.29.0` 处理 `cache_salt` 编码。因此先启动 vLLM-Ascend 并确认 `http://127.0.0.1:8000/version` 可访问，再启动或重启 Conductor。
- 固定的 vLLM / vLLM-Ascend 0.30.0 低于 0.31.0rc3，`cache_salt` 使用旧编码；Conductor 启动时通过 `http://127.0.0.1:8000/version` 探测到 0.30.0 后自动按对应编码处理。不要把 0.31.0rc3 及以上引擎混入同一上下文。
- vLLM-Ascend 进程重启后事件序号从新进程重新开始；若 Conductor 没有随之重启，新序号可能小于 Conductor 已记录的序号而被忽略。重启 vLLM-Ascend 后同步重启 `mooncake-conductor.service` 重新订阅，索引从之后的新事件重新累积。
- 修改后执行：

```bash
sudo systemctl daemon-reload
sudo systemctl restart vllm-ascend.service
sudo systemctl restart mooncake-conductor.service
```

## 5. 调整 Mooncake Store master 启动配置

前提：master 必须用 `-DENABLE_KV_EVENTS=ON` 编译，并且包含完整 KV 事件发布实现（提交 `7e8ca11d [Store] Complete KV event publication (#3818)` 及之后）。`v0.3.13.post1` 早于该提交，不要直接与主线 Conductor 配套使用。

方式 A：在现有 `master.json` 中开启（与 master 其他配置合并）：

```json
{
  "enable_kv_events": true,
  "kv_events_bind_endpoint": "tcp://127.0.0.1:7557",
  "kv_events_backend_id": "store-node-1",
  "kv_events_model_name": "qwen2.5",
  "kv_events_lora_name": "",
  "kv_events_block_size": 32,
  "kv_events_dp_rank": 0,
  "kv_events_emit_object_key": true,
  "kv_events_emit_legacy_compat": true,
  "kv_events_queue_capacity": 65536
}
```

方式 B：在 systemd unit 的启动命令追加 gflags（`systemctl edit` 同样需要重写 `ExecStart=`）：

```ini
[Service]
ExecStart=
ExecStart=/usr/local/bin/mooncake_master --config_path=/etc/mooncake/master.json \
  --enable_kv_events=true \
  --kv_events_bind_endpoint=tcp://127.0.0.1:7557 \
  --kv_events_backend_id=store-node-1 \
  --kv_events_model_name=qwen2.5 \
  --kv_events_block_size=32 \
  --kv_events_dp_rank=0 \
  --kv_events_emit_object_key=true
```

注意：

- `--enable_kv_events=true` 时 `kv_events_bind_endpoint` 与 `kv_events_backend_id` 都必填；ZMQ 绑定失败时 master 会报错并继续以发布关闭状态运行。
- `kv_events_model_name`、`kv_events_block_size`、`kv_events_lora_name`、`kv_events_dp_rank` 必须与 Conductor 中同一上下文一致；Conductor 中对应条目写 `type: Mooncake`，不要写 `engine_http_base_url`。
- 保持 `kv_events_emit_object_key=true`；设为 `false` 时 master 不产生 `stored`/`removed` 事件。
- master 无 replay 服务，序列缺口会使 Conductor 将该来源标记 stale（丢弃该来源后续事件）；master 重启后事件序号从 1 重新计数。观察到 stale 或在 master 重启后，重启 `mooncake-conductor.service` 以重新订阅：

```bash
sudo systemctl restart mooncake-conductor.service
```

- 检查 master 事件发布状态（管理端口为 `--metrics_port`，默认 `9003`）：

```bash
curl -fsS http://127.0.0.1:9003/kv_events/status
```

确认 `"enabled": true`、`published_batches` 随写入增长、`dropped_events` 不持续增长。

## 6. 同机共存检查（首次部署与每次升级前）

```bash
# 1. systemd 侧无同名/孤儿 unit
systemctl list-units --all --type=service | grep mooncake-conductor

# 2. 端口未被占用（Conductor 端口、Mooncake master 7557、vLLM DP8 的 5557..5572）
ss -lntp | grep -E ':(13333|13334|7557|555[7-9]|556[0-9]|557[0-2])\b'

# 3. 项目目录独立，数据在项目根下
ls -ld /opt/mooncake-conductor/{deploy,data,backups}
```

任何一项不符合（端口被其他服务占用、已有同名 unit 指向其他目录、数据目录不在项目根下）先停止并处理，再执行升级。不要复用本机其他 Mooncake 实例的 master 端口/RPC 端口或 ZMQ 端口。

## 7. 备份、升级与回滚

### 升级前备份

在 `deploy/` 内执行；文件名带旧版本号与日期：

```bash
mkdir -p ../backups
(cd .. && tar -cf - data deploy/conductor.env deploy/conf) \
  | zstd -o ../backups/conductor.bak.<旧版本号>.$(date +%Y%m%d).tar.zst
```

恢复（在 `deploy/` 内执行，路径相对项目根）：

```bash
zstd -dc ../backups/conductor.bak.<旧版本号>.<日期>.tar.zst | tar -xf - -C ../
```

本应用索引完全在内存中，重启后按新事件重建；`data/` 不保存索引状态，备份主要用于保留配置与兼容后续扩展。

### 升级

固定顺序：

1. 共存检查（第 6 节）。
2. 升级前备份（上一节）。
3. 停止服务并解压覆盖 `deploy/`（发布包不包含 `conductor.env` 与用户配置，二者保留）：

```bash
sudo systemctl stop mooncake-conductor.service
cd /opt/mooncake-conductor
zstd -dc mooncake-conductor-openeuler-22.03-sp4-<arch>-<新版本号>.tar.zst \
  | tar -xf - --strip-components=1 -C deploy/
```

4. 对照新包 `deploy/conf/conductor_config.example.yaml` 和第 8 节变更日志，补齐 `deploy/conductor.env` 与 `deploy/conf/conductor_config.yaml` 中新增项。
5. 如果 unit 文件有变更，重新 `install` 到 `/etc/systemd/system/`；执行 `sudo systemctl daemon-reload`。
6. 启动并验证：

```bash
sudo systemctl start mooncake-conductor.service
systemctl status mooncake-conductor --no-pager
journalctl -u mooncake-conductor -n 100 --no-pager
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:13333/services
```

7. 验证稳定后再删除 `deploy/` 内上一版本发布包。

### 回滚

1. 停止服务，解压旧版本发布包覆盖 `deploy/`（unit 文件随之恢复，重新安装并 `daemon-reload`）。
2. 恢复升级前备份的 `conductor.env` 与 `conf/`。
3. 启动并验证 `/services` 返回 200、日志无 stale 错误。
4. 若重启后 publisher 事件流持续异常，按第 5 节重启 Conductor 重新订阅。

## 8. 变更日志（v1 基线）

`.env` 变量（`conductor.env`）：

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `CONDUCTOR_CONFIG_PATH` | `$HOME/.mooncake/conductor_config.json` | 必填；systemd 下显式设为绝对路径，如 `/opt/mooncake-conductor/deploy/conf/conductor_config.yaml` |
| `CONDUCTOR_LOG_LEVEL` | `info` | `debug` / `info` / `warn` / `error`，不区分大小写，日志输出到 stderr，由 journald 收集 |

配置文件 `conf/conductor_config.yaml` 顶层键：

| 键 | 默认 | 说明 |
| --- | --- | --- |
| `http_server_port` | 无配置文件时 13333 | HTTP 入口端口 |
| `rpc_server_port` | 13334 | RPC 端口；`0` 关闭 |
| `max_blocks_per_context` | 200000 | 每上下文前缀容量，`0` 不限制 |
| `kvevent_instance` | 空 | 静态 publisher 条目；每项 `type` 为 `vLLM`/`SGLang`/`Mooncake` |

升级时必须逐条对照本节：新增变量要补进 `.env`/配置，废弃变量要从旧文件中删除。
