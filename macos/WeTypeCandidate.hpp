#pragma once

#include <cstdint>
#include <string>
#include <vector>

struct Candidate {
    std::string text;
    std::string id;
    std::uint32_t cover;
};

// Replay may reorder entries or regenerate their IDs. A different input span
// represents a different selection even when the displayed text is identical.
inline const Candidate *resolvePreviewCandidate(const Candidate &shown,
                                                const std::vector<Candidate> &page,
                                                const std::vector<Candidate> &live) {
    auto uniqueMatch = [&](const std::vector<Candidate> &items, bool useID) {
        const Candidate *found = nullptr;
        for (const auto &item : items) {
            if (item.text != shown.text || item.cover != shown.cover || (useID && item.id != shown.id)) continue;
            if (found) return static_cast<const Candidate *>(nullptr);
            found = &item;
        }
        return found;
    };
    if (!shown.id.empty() && uniqueMatch(page, true)) {
        if (auto match = uniqueMatch(live, true)) return match;
    }
    return uniqueMatch(page, false) ? uniqueMatch(live, false) : nullptr;
}
