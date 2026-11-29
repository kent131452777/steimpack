# SteimPack

SteimPack 是一个纯 MoonBit 整数波形编解码库，支持 miniSEED 2 和 3、Steim-1 和 Steim-2。可以从多台站档案中截取事件前后的采样，核对补传后的最终覆盖时段，或将旧记录迁移为 miniSEED 3。Linux 用户可直接下载原生校验器检查文件和管道。

## 在 MoonBit 中使用

```sh
moon add kent131452777/steimpack
```

在使用该库的包的 `moon.pkg` 中导入所需的接口。

```moonbit
import {
  "kent131452777/steimpack" @wave,
  "kent131452777/steimpack/codec",
  "kent131452777/steimpack/mseed",
  "kent131452777/steimpack/timeline",
}
```

`@mseed.parse(bytes)` 读取一条记录并校验 miniSEED 3 的 CRC-32C。`@wave.samples(record)` 返回有符号整数采样，`@wave.verify_samples(record)` 可在不保留解码数组的情况下检查整个波形。`@timeline.Tracker::new()` 创建时间轴，每次调用 `tracker.step(record)` 返回该来源的连续性事件。写入时，`@wave.pack_record` 返回编码后的字节和实际消耗的点数，遇到 Steim-2 无法表示的跃变时从下一条记录重新开始。[跨午夜读写示例](examples/records/main.mbt) · [MoonCakes API](https://mooncakes.io/docs/kent131452777/steimpack)

```sh
moon run examples/records --target js
```

## 用命令行处理波形

从发布页下载 `steimpack.cjs`，用 Node.js 运行。下列命令使用仓库内的 Albuquerque 台站五分钟样本。可以把同名路径替换成自己的文件。[下载 CLI](https://github.com/kent131452777/steimpack/releases/latest/download/steimpack.cjs) · [台站样本](tests/data/station.mseed)

**检查档案。** 每条记录输出一行 JSON，包括文件偏移、长度、源标识、纳秒级 UTC 起点、编码和采样数。适合定位时间间断或无法读取的记录。

```sh
node steimpack.cjs inspect tests/data/station.mseed -o records.jsonl
```

**分析多台站档案。** 下面把同一时段的 Albuquerque 和 College 两个台站放在一份档案里。第一条分析命令列出每个来源的间断、重叠、采样率变化和无法判断的记录。第二条只导出 College 的 6,000 个采样。多个 `--sid` 可以一起使用，保留记录在档案里的顺序。[College 台站样本](tests/data/cola.mseed)

```sh
cat tests/data/station.mseed tests/data/cola.mseed > stations.mseed
node steimpack.cjs timeline stations.mseed
node steimpack.cjs decode stations.mseed --sid FDSN:IU_COLA_00_B_H_Z -o cola.i32
```

在 Windows 命令提示符中，可以用下面的二进制复制命令生成同一份输入文件。后续 `node` 命令也可直接在 PowerShell 运行，`-o` 会按原始字节写出结果。

```bat
copy /b tests\data\station.mseed+tests\data\cola.mseed stations.mseed
```

样本中 College 有三处 1 微秒的时间偏差。`--tolerance-ns 1000` 可忽略含边界在内的这类偏差。事件给出源标识、当前记录的 UTC 起点与原始字节偏移。间断和重叠的 `deltaNs` 分别为正数和负数，以十进制字符串保留精度。最后一行汇总本次扫描。

**提取事件窗口。** 下列命令从 Albuquerque 通道截取 06:32:00 至 06:32:10 UTC 的 200 个采样。起点包含在内，终点排除。`decode` 可直接输出供 NumPy 使用的小端 int32。`select` 复制含有任一命中采样的整条原始记录，保留字节序、校验和及附加信息，也适用于浮点波形。两条命令都支持只给一个时间边界。

```sh
node steimpack.cjs decode tests/data/station.mseed --from 2010-02-27T06:32:00Z --until 2010-02-27T06:32:10Z -o event.i32
node steimpack.cjs select tests/data/station.mseed --from 2010-02-27T06:32:00Z --until 2010-02-27T06:32:10Z -o original-records.mseed
```

**盘点回补后的覆盖时段。** `availability` 读完整份档案后按来源和时间输出区间。重复记录只计一次，晚到的记录可以填平缺口。College 样本在 1 微秒容差下合为一个区间，实际覆盖 299.999999 秒，合并时跨过的两个缺口共计 2 微秒。程序分别写入 `coveredNs` 和 `bridgedNs`。

```sh
node steimpack.cjs availability tests/data/cola.mseed --tolerance-ns 1000
```

**导出样本。** 将整数波形交给 NumPy、绘图工具或其他处理程序。这个文件有 6,000 个小端四字节整数，按原始记录顺序排列。

```sh
node steimpack.cjs decode tests/data/station.mseed -o station.i32
python -c "import numpy as np; x=np.fromfile('station.i32', dtype='<i4'); print(len(x), x.min(), x.max())"
```

**迁移或重新编码。** 迁移已有档案时，每条源记录独立转换，保留台站标识、起点和记录间间断。从连续的原始采样开始时，提供台站标识、UTC 起点与采样率。

```sh
node steimpack.cjs repack tests/data/station.mseed -o station-v3.mseed --encoding steim2
node steimpack.cjs encode station.i32 -o continuous.mseed --sid FDSN:IU_ANMO_00_B_H_Z --start 2010-02-27T06:30:00.019538Z --rate 20 --encoding steim1
```

`--frames N` 限制单条输出记录的 64 字节帧数，默认 63。省略文件名或使用 `-` 可读写标准流。输出到文件时，整个操作成功后才替换目标文件。写到标准输出时，出错前已输出的记录可能已被下游读取。

## 在 Linux 上校验档案

发布页提供 x86-64 和 ARM64 原生可执行文件。在 Ubuntu 22.04 上构建，使用系统的 glibc，运行时无需安装 MoonBit、Node.js 或 Python。以下命令按当前 CPU 选择压缩包并核对 SHA-256。[下载与校验和](https://github.com/kent131452777/steimpack/releases/latest)

```sh
base=https://github.com/kent131452777/steimpack/releases/download/v0.3.0
archive="steimcheck-linux-$(uname -m).tar.gz"
curl -fsSLO "$base/$archive"
curl -fsSLO "$base/SHA256SUMS"
sha256sum --check --ignore-missing SHA256SUMS && tar -xzf "$archive"
./steimcheck tests/data/station.mseed
```

这份样本的结果是 `{"records":15,"samples":6000,"bytes":7680,"mode":"waveform"}`。也可以把记录送入 `./steimcheck -`。遇到损坏记录时，程序以非零状态退出，并在标准错误报告字节位置。默认检查整数波形，包含压缩数据的末样本 Xn。对包含其他编码的档案可用 `--headers-only` 检查记录结构和 miniSEED 3 校验和。

## 格式与验证

| 能力 | 范围 |
| --- | --- |
| miniSEED 2 输入 | 128 字节至 16 MiB 的记录，独立识别头部和数据字节序，应用时间修正。可迁移 200/201 事件检测和 500 时钟异常信息 |
| miniSEED 3 输入、输出 | CRC-32C、UTC 纳秒、采样率或周期、标志、发布版本、JSON 扩展头 |
| 波形读取 | Steim-1、Steim-2、16 位和 32 位有符号 PCM |
| 波形写入 | 大端 Steim-1、Steim-2 帧，带校验的 miniSEED 3 记录 |
| 连续性检查 | 不同来源分别跟踪，支持重复与乱序记录、采样率或周期变化、纳秒容差 |
| 兼容性验证 | FDSN 官方样本、四组传统字节序样本、两个真实台站、每种编码一百万点的独立解码 |

[逐项支持范围与边界](docs/format.md) · [构建、复现验证及数据来源](docs/verification.md) · [MIT 许可证](LICENSE)
