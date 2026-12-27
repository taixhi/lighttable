# Lighttable

Lighttable is a native macOS photo viewer for editing a shoot down to the frames you want to keep. Browse camera folders and Apple Photos side by side, inspect the details, and teach Lighttable what makes one composition work better than another.

![Lighttable showing the Grand Tetons, the viewer toolbar, and camera settings for a paired JPEG and DNG](docs/viewer.png)

*Press I to inspect the JPEG and RAW file together. The demo uses sample filenames.*

## From a full shoot to a shortlist

**Bring the library together.** Browse folders, albums, and Apple Favorites in one window. Lighttable groups paired RAW and JPEG files into one thumbnail. The **Combined** view uses filenames, capture times, and available dimensions to hide likely duplicates across folders and Apple Photos. Check **In both** or **In files but not in Photos** before importing a selection.

**Inspect a frame.** Open a photo from the library grid. Double-click a detail to zoom to 2× or pinch to zoom up to 8×. Check the camera and exposure settings in the info panel, share a frame, or reveal the source file in Finder.

**Compare the alternatives.** In **Discover**, choose **Compare framing** to see a similar shot alongside your pick. Use **Show in All Photos** to jump back to the surrounding frames in the folder library or Apple Photos grid. The photo stays highlighted for four seconds so you can spot it in a burst.

**Make a second pass.** Start with **Best overall**, then switch to **Unreviewed** to see what you missed. **Hidden gems** favors unreviewed photos that score well even when they look different from your reference. Favorite the keepers and hide the rest without changing the original files.

### Viewer shortcuts

| Key | Action |
| --- | --- |
| ← / → | Previous or next photo |
| I | Toggle photo information |
| F | Toggle favorite |
| H | Hide or unhide |
| Space / Esc | Return to the grid |

## Build and run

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

## Train your taste

![Lighttable comparing two views of the Grand Tetons reflected in water, one with more sky and the other with reeds in the foreground](docs/comparison.png)

*Same peaks, same reflection. Which frame would you print? The screenshot shows the comparison view with sample library counts.*

Allow Photos access to include your Apple Photos library. Open **Discover** and choose **Train my taste** once the first photos are indexed. Click the frame you prefer or use the keyboard.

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

## Performance on large libraries

The grid, viewer, and indexer use different image sizes so scrolling through a shoot doesn’t require decoding every original at full resolution.

| When you… | What Lighttable does |
| --- | --- |
| Scroll the grid | Requests 480-pixel thumbnails as cells appear. A separate queue for larger previews keeps the viewer from waiting behind a long list of thumbnail requests. |
| Open a photo | Displays a cached thumbnail when available while loading a preview targeting 3,200 pixels. The shared image cache has a 320 MiB cost limit. Zoom magnifies the preview, so it may show less detail than the original at high magnification. |
| Vote on a pair | Starts loading up to three more pairs while you compare the current two. Training waits for the larger preview of each frame instead of enlarging a grid thumbnail. |
| Index an iCloud library | Checks locally available previews first, then retries missing Apple Photos previews with network access. Up to five preview requests run concurrently. Picks appear as indexing progresses. |
| Restart or rescan | Reuses Vision features and DINOv2 vectors stored in SQLite by photo ID and modification time. Unchanged photos with cached features skip image analysis. |
| Change your mind | Refits the small ranking model from saved votes and cached vectors. Undoing a vote doesn’t require running DINOv2 across the library again. |

The first scan can take time, especially when originals are in iCloud. You can pause indexing in **Discover** and resume later.

## Local data

Indexing and learning happen on your Mac. Apple may download photos from iCloud. Lighttable stores its index and vote history under `~/Library/Application Support/Lighttable/`. You can place a `Reference.jpg` there to seed discovery before your first vote.

Voting, favoriting, and hiding in Lighttable leave your originals alone. Separate Apple Photos import and deletion actions change your library after confirmation.

See the DINOv2 [license](Resources/Dino-LICENSE.txt) and [notice](Resources/Dino-NOTICE.txt).
