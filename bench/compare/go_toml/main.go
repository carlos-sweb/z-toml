package main

import (
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"time"

	toml "github.com/pelletier/go-toml/v2"
)

var caseIDs = []string{
	"cargo_workspace",
	"pyproject_large",
	"numbers_heavy",
	"strings_multiline",
	"datetimes_heavy",
	"small_config",
}

func countNodes(v any) uint64 {
	switch x := v.(type) {
	case map[string]any:
		var n uint64 = 1
		for _, val := range x {
			n += countNodes(val)
		}
		return n
	case []any:
		var n uint64 = 1
		for _, elem := range x {
			n += countNodes(elem)
		}
		return n
	case []map[string]any:
		var n uint64 = 1
		for _, elem := range x {
			n += countNodes(elem)
		}
		return n
	default:
		return 1
	}
}

func median(samples []float64) float64 {
	sort.Float64s(samples)
	return samples[len(samples)/2]
}

func main() {
	corpusDir := "bench/compare/corpus"
	if len(os.Args) > 1 {
		corpusDir = os.Args[1]
	}

	fmt.Print(`{"engine":"go_toml","version":"2.2.4","cases":{`)

	for idx, cid := range caseIDs {
		path := filepath.Join(corpusDir, cid+".toml")
		input, err := os.ReadFile(path)
		if err != nil {
			fmt.Fprintf(os.Stderr, "read %s: %v\n", path, err)
			os.Exit(1)
		}

		isSmall := len(input) < 4096
		parseIters := 6
		strIters := 6
		if isSmall {
			parseIters = 10000
			strIters = 10000
		} else if len(input) < 500000 {
			parseIters = 12
			strIters = 12
		}

		var warm map[string]any
		if err := toml.Unmarshal(input, &warm); err != nil {
			fmt.Fprintf(os.Stderr, "go-toml parse %s: %v\n", cid, err)
			os.Exit(1)
		}
		checksum := countNodes(warm)
		warmOut, err := toml.Marshal(warm)
		if err != nil {
			fmt.Fprintf(os.Stderr, "go-toml marshal %s: %v\n", cid, err)
			os.Exit(1)
		}
		strBytes := len(warmOut)

		parseSamples := make([]float64, 5)
		for s := 0; s < 5; s++ {
			t0 := time.Now()
			for it := 0; it < parseIters; it++ {
				var m map[string]any
				if err := toml.Unmarshal(input, &m); err != nil {
					os.Exit(1)
				}
				if len(m) == 0 {
					os.Exit(2)
				}
			}
			parseSamples[s] = float64(time.Since(t0).Nanoseconds()) / float64(parseIters)
		}
		parseNs := median(parseSamples)
		parseMbps := (float64(len(input)) / (1024.0 * 1024.0)) / (parseNs / 1e9)

		strSamples := make([]float64, 5)
		for s := 0; s < 5; s++ {
			t0 := time.Now()
			for it := 0; it < strIters; it++ {
				b, err := toml.Marshal(warm)
				if err != nil || len(b) == 0 {
					os.Exit(1)
				}
			}
			strSamples[s] = float64(time.Since(t0).Nanoseconds()) / float64(strIters)
		}
		strNs := median(strSamples)
		strMbps := (float64(strBytes) / (1024.0 * 1024.0)) / (strNs / 1e9)

		if idx != 0 {
			fmt.Print(",")
		}
		fmt.Printf(`"%s":{"bytes":%d,"parse_mbps":%.2f,"parse_ns":%.1f,"stringify_mbps":%.2f,"stringify_ns":%.1f,"stringify_bytes":%d,"checksum":%d}`,
			cid, len(input), parseMbps, parseNs, strMbps, strNs, strBytes, checksum)
	}

	fmt.Println("}}")
}
