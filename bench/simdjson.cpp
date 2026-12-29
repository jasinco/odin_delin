// The same measurement for simdjson's DOM parser, for .json files:
//   g++ -O3 -DNDEBUG -march=native simdjson.cpp <simdjson.cpp from singleheader> -I<its directory>
#include "simdjson.h"
#include <chrono>
#include <cstdio>

int main(int argc, char **argv) {
	using clock = std::chrono::steady_clock;
	auto since = [](clock::time_point t) { return std::chrono::duration<double>(clock::now() - t).count(); };
	for (int i = 1; i < argc; i++) {
		simdjson::padded_string json;
		if (simdjson::padded_string::load(argv[i]).get(json)) return 1;
		simdjson::dom::parser parser;
		double best = 1e9;
		for (auto start = clock::now(); since(start) < 0.4;) {
			auto run = clock::now();
			simdjson::dom::element doc;
			if (parser.parse(json).get(doc)) return 1;
			best = std::min(best, since(run));
		}
		printf("%-40s %6.2f GB/s\n", argv[i], json.size() / best / 1e9);
	}
}
