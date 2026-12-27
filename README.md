# Lighttable

A native macOS app that learns which photographs you’d keep. Browse Apple Photos and camera folders together, compare two frames at a time, and get a shortlist that changes as you vote.

![Lighttable comparing two views of the Grand Tetons reflected in water, one with more sky and the other with reeds in the foreground](docs/comparison.png)

*Same peaks, same reflection. Which frame would you print? The screenshot shows the comparison view with sample library counts.*

## Try it

On an Apple silicon Mac with recent macOS, install Xcode Command Line Tools and [uv](https://docs.astral.sh/uv/). Then run

```sh
git clone https://github.com/taixhi/lighttable.git
cd lighttable
./build.sh
open .build/Lighttable.app
```

The first build downloads Meta’s [DINOv2](https://github.com/facebookresearch/dinov2) ViT-S/14 weights, checks their SHA-256 digest, and converts them to Core ML. Subsequent builds reuse the compiled model. The app runs without a Python environment.

Lighttable looks in **iCloud Drive → Photos** by default. To use a different folder, quit the app, set the path, and reopen it.

```sh
defaults write io.github.taixhi.Lighttable PhotoFolder -string "$HOME/Pictures/Camera"
```

Allow Photos access to include your Apple Photos library. Open **Discover** and choose **Train my taste** once the first photos are indexed. Lighttable preloads the next three pairs while you decide.

| Key | Vote |
| --- | --- |
| ← or → | Prefer the left or right frame |
| ↑ | Keep both |
| ↓ | Pass on both |
| Space | Skip without teaching the model |

Choose **Show picks** to see the ranking. On any pick, use **Compare framing** to find a close alternative or **More like this** to explore similar photos.

## How it learns

A preference for one mountain photo could mean you like mountains. It could also mean you like a low horizon. Lighttable mixes comparisons across subjects with close calls from the same scene to help distinguish the two.

- **Pair selection** uses Apple Vision similarity and a 4 × 4 map of edges to look for related frames with different compositions.
- **Ranking** uses a 384-dimensional DINOv2 vector for each image. A regularized logistic model learns from the difference between the winning and losing vectors. Both and neither give weaker signals relative to the average photo you’ve compared. The image encoder stays fixed.
- **Diversity** limits how much a run of similar shots taken together can dominate the shortlist.

## Local data

Indexing and learning happen on your Mac. Apple may download photos from iCloud. Lighttable stores its index and vote history under `~/Library/Application Support/Lighttable/`. You can place a `Reference.jpg` there to seed discovery before your first vote.

Voting, favoriting, and hiding in Lighttable leave your originals alone. Separate Apple Photos import and deletion actions change your library after confirmation.

See the DINOv2 [license](Resources/Dino-LICENSE.txt) and [notice](Resources/Dino-NOTICE.txt).
