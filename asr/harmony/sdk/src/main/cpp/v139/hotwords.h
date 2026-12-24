#pragma once
#include "sherpa-onnx/csrc/context-graph.h"
#include "sherpa-onnx/csrc/utils.h"
#include "sherpa-onnx/csrc/text-utils.h"
#include <cmath>
#include <algorithm>
#include <fstream>
#include <sstream>
#include <stdexcept>

namespace v139 {
struct HotwordConfig {
  std::vector<std::string> lines;
  float score=1.0f;
  std::string tokensPath,vocabPath;
};
struct EncodedHotwords {
  std::vector<std::vector<int32_t>> ids;
  std::vector<float> scores;
  size_t unknownRows=0;
};
inline EncodedHotwords EncodeHotwordConfig(const HotwordConfig& config) {
  EncodedHotwords encoded;
  if(config.lines.empty())return encoded;  // No tokenizer I/O on the old path.
  if(!std::isfinite(config.score)||config.score<0||config.score>5)throw std::runtime_error("hotwordsScore must be finite in 0..5");
  std::ifstream tokens(config.tokensPath),vocab(config.vocabPath);
  if(!tokens.good()||!vocab.good())throw std::runtime_error("hotwords require matching tokens.txt and bbpe.vocab");
  std::ostringstream text;
  for(const auto& line:config.lines){
    if(!sherpa_onnx::IsUtf8(line)||line.find('\0')!=std::string::npos||line.find('\n')!=std::string::npos||line.find('\r')!=std::string::npos)throw std::runtime_error("each hotword must be one valid UTF-8 line");
    text<<line<<'\n';
  }
  sherpa_onnx::SymbolTable table(config.tokensPath);
  // Encoding is temporary; retain only each stream's independent context graph.
  ssentencepiece::Ssentencepiece tokenizer(vocab,1);
  std::istringstream input(text.str());
  if(!sherpa_onnx::EncodeHotwords(input,"bbpe",table,&tokenizer,&encoded.ids,&encoded.scores)||encoded.ids.empty())throw std::runtime_error("cannot encode hotwords with this model tokenizer");
  for(const auto& ids:encoded.ids){if(ids.empty())throw std::runtime_error("empty encoded hotword");if(table.Contains("<unk>")&&std::find(ids.begin(),ids.end(),table["<unk>"])!=ids.end())++encoded.unknownRows;}
  for(auto score:encoded.scores)if(!std::isfinite(score)||score<0)throw std::runtime_error("invalid per-hotword score");
  return encoded;
}
inline std::unique_ptr<sherpa_onnx::ContextGraph> MakeHotwordGraph(const HotwordConfig& config,size_t* rows=nullptr,size_t* unknownRows=nullptr) {
  if(config.lines.empty())return {};
  auto encoded=EncodeHotwordConfig(config);if(rows)*rows=encoded.ids.size();if(unknownRows)*unknownRows=encoded.unknownRows;
  return std::make_unique<sherpa_onnx::ContextGraph>(encoded.ids,config.score,encoded.scores);
}
} // namespace v139
