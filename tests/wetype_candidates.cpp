#include "../macos/WeTypeCandidate.hpp"

#include <cassert>

int main() {
    const Candidate first{"市", "a", 2};
    const Candidate other{"市", "b", 2};
    const Candidate shorter{"市", "a", 1};
    std::vector<Candidate> page{first, other, shorter};
    std::vector<Candidate> live{other, shorter, first};
    assert(resolvePreviewCandidate(page[0], page, live) == &live[2]);
    assert(resolvePreviewCandidate(page[1], page, live) == &live[0]);

    live = {shorter};
    assert(!resolvePreviewCandidate(first, page, live));
    live = {{"市", "new", 2}};
    assert(!resolvePreviewCandidate(first, page, live));
    page = {first};
    assert(resolvePreviewCandidate(first, page, live) == &live[0]);
    live = {first, first};
    assert(!resolvePreviewCandidate(first, page, live));
    page = {first, first};
    live = {first};
    assert(!resolvePreviewCandidate(first, page, live));
    page = {{"市", "", 2}};
    live = {{"市", "", 2}, other};
    assert(!resolvePreviewCandidate(page[0], page, live));
    live = {{"事", "", 2}};
    assert(!resolvePreviewCandidate(page[0], page, live));
}
