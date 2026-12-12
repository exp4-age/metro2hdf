# metro2hdf

Group metro measurement files by run and write to a single hdf5 file per run.

> ⚠️ The hdf5 file structure may differ from the python version of `metro2hdf`!

## Installation

### Download a binary release

Prebuilt binaries are available on the
[releases page](https://github.com/exp4-age/metro2hdf/releases).
Download and extract the archive for your platform, then run the binary
from the command line.

### Build with zig

Alternatively, `metro2hdf` can be build from source with
[zig](https://ziglang.org/download/) version 0.17.0:

```bash
git clone https://github.com/exp4-age/metro2hdf.git
cd metro2hdf
zig build -Doptimize=ReleaseFast run -- --glob "raw/*"
```

## Usage

```console
Usage: metro2hdf [options]...

  Reads and processes metro data files and writes the datasets
  into HDF5 files grouped by run.

Input Options:
  -g, --glob [pattern]        glob string for selecting metro run
                              files from a recursive walk over the
                              current working directory
                              (default: "*")
  -e, --exclude [channel]     exclude matching channels from
                              processing (can be a glob string)
  -i, --include [channel]     include only matching channels in
                              the processing

Output Options:
  -o, --output-dir [dir]      write hdf5 files into the specified
                              directory (default: ".")
  --short-names               shorten the output names to num.h5
                              (if there are multiple runs with
                              the same run number, only the first
                              one is processed)
  --replace                   overwrite existing files
  --chunk-size [bytes]        write datasets in chunks with given
                              size, e.g. 100KiB
  --log-file [file]           write logs to a file in the output
                              directory instead of stderr

HPTDC Options:
  --rebuild-tables            force rebuild of step tables by
                              searching for scan and step markers

HPTDC Options (GRPS mode):
  --coinc-type [EP|EI]        type of recorded particles (default: "EP")
  --max-coinc [num]           maximum number of coincident particles
                              of the same type (default: 7)
  --legacy-names              use old event names, e.g. EEEP

HPTDC Options (HITS mode):
  --hit-filter [mask]         specify a mask filter for the tdc
                              channels (default: "01111111")
  --mcp-channel [num]         tdc channel number of the MCP
                              (default: 6) from 0 to 7

General Options:
  -h, --help                  print this help and exit
```

### Example

> 🛈 `metro2hdf` searches for input files starting from the current
> working directory. Absolute paths or `"../*"` in the glob string
> are not supported.

```bash
metro2hdf --glob "raw/*" --output-dir "events"
```

> 🛈 On Windows the equivalent glob string would be `"raw\\*"`.

### Processing HPTDC data

HPTDC data (`.tdc` files) are processed based on the HPTDC mode:

Coincidence data (HPTDC `GRPS` mode) is sorted into events by
accumulating all particles detected in between two bunch markers.
This replaces the previously used separate `sort_events` program.
All coincidences up to `9E9P` are processed. Higher coincidences
are currently not supported.

> ⚠️ This version of `metro2hdf` uses the naming convention `{m}E{n}P`!
> If `m` or `n` is `0`, the corresponding particle is omitted, e.g. `3E`.

Non-coincidence data (HPTDC `HITS` mode) is also sorted into events, but
instead using the MCP channel as the start of an event. If a channel
triggered multiple times before the next MCP signal the additional
signals are discarded and the first time is used.

> ⚠️ For the metro `dld_rd` device the data in `dld_rd#raw` may not
> match the processed `HITS` data because of a bug in metro!

### HDF5 data structure

The data in the hdf5 file is organized by scan index and step value.
In case of a single measurement without steps this will look like this:

```console
/
├─ 0                        <- scan index
|  ├─ 0.0                   <- step value
|  |  ├─ 1E                 <- coincidence events
|  |  ├─ 2E
|  |  ├─ 2E1P
|  |  ├─ ...
|  |  ├─ flowmeter#a1       <- continuous metro data channel
|  |  ├─ photodiode#value
|  |  ├─ ...
|  ├─ by_idx                <- access data by step index instead of step value
|  |  ├─ 0                  <- step index
|  |  |  ├─ 1E              <- points to the same dataset as "0/0.0/1E"
|  |  |  ├─ ...
```

### Chunked datasets

The data can be parsed and written in chunks by specifying a chunk
size with the argument `--chunk-size BYTES`. The size can be given
as a number or a number with a unit suffix, e.g. `10240` or `10KiB`.
The chunking will apply to all continuous data streams.

> ⚠️ In cases of large chunk sizes with many small datasets, this
> will produce many partially empty chunks resulting in overly large
> HDF5 files.

This probably only makes sense for very large datasets, that can't
be loaded into memory completely.

> ⚠️ This is not available yet for coincidence events!

### Exclude channels

Channels may be excluded by either listing the unwanted channels
`--exclude "channel"` or including only the desired channels with
`--include "channel"`. Multiple channels may be excluded / included:
`-i "channel1" -i "channel2"`. The given strings are `glob` matched
with the detected channels, e.g. `-e "coinc2_rd!*"` skips most
coincidence data channels, which are useful during data acquisition
but usually not used in data evaluation. In order to only get the
sorted events `-i "coinc2_rd#groups"` can be used.

The include list (if not empty) is matched first, any 'surviving'
channels are then tested for matches in the exclude list.
