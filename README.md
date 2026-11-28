# SteimPack

SteimPack 是一个纯 MoonBit 整数波形编解码库。它能从地震台站常用的 miniSEED 2 和 3 文件中还原有符号采样值，也能把采样值压缩成标准 miniSEED 3 记录。库提供 Steim-1、Steim-2 和记录级 API，命令行支持文件和管道。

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
}
```

`@mseed.parse(bytes)` 读取一条完整记录并校验 miniSEED 3 的 CRC-32C。`@wave.samples(record)` 返回按采集顺序排列的 `Array[Int32]`。写入时，`@wave.pack_record` 返回编码后的字节和实际消耗的点数。Steim-2 遇到超出 30 位的相邻差值时会在跃变前结束当前记录，以便下一条从真实幅值重新开始。仓库提供跨午夜的读写示例，可在 JS 或 Wasm GC 上运行。[完整示例](examples/records/main.mbt) · [MoonCakes API](https://mooncakes.io/docs/kent131452777/steimpack)

```sh
moon run examples/records --target js
```

## 用命令行处理波形

从发布页下载 `steimpack.cjs`，用 Node.js 运行。下列命令使用仓库内的 Albuquerque 台站五分钟样本。可以把同名路径替换成自己的文件。[下载 CLI](https://github.com/kent131452777/steimpack/releases/latest/download/steimpack.cjs) · [台站样本](tests/data/station.mseed)

**检查档案。** 每条记录输出一行 JSON，包括文件偏移、长度、源标识、纳秒级 UTC 起点、编码和采样数。适合定位时间间断或无法读取的记录。

```sh
node steimpack.cjs inspect tests/data/station.mseed -o records.jsonl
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

## 格式与验证

| 能力 | 范围 |
| --- | --- |
| miniSEED 2.4 输入 | 固定头与 100、1000、1001 块，独立识别头部和数据字节序，应用时间修正 |
| miniSEED 3 输入、输出 | CRC-32C、UTC 纳秒、采样率或周期、标志、发布版本、JSON 扩展头 |
| 波形读取 | Steim-1、Steim-2、16 位和 32 位有符号 PCM |
| 波形写入 | 大端 Steim-1、Steim-2 帧，带校验的 miniSEED 3 记录 |
| 兼容性验证 | FDSN 官方金标、四组传统字节序样本、真实台站记录、每种编码一百万点的独立解码 |

[逐项支持范围与边界](docs/format.md) · [构建、复现验证及数据来源](docs/verification.md) · [MIT 许可证](LICENSE)
