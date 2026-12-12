/// Frames the bar motion test recorded on an iPhone 17 simulator sharing a loaded test Mac
/// (2026-12-11, five tries of `testBarFollowsTheScrollFrameByFrame`), as its "bar frames"
/// attachments write them: the slow drags of the two tries whose stalls the check did not yet
/// read. Try 1's drag down draws, in two late samples, a model set between two samples (frames 15
/// and 18); its drag up steps over an 89 ms stall (frame 22); try 2's drag up draws, in a late
/// sample, a model on the collapse's curve off the straight line between the two samples (frame
/// 16). `BarMotionCheckTests.theCheckReadsRecordedStalls` feeds them to the check itself (`BarMotionCheck`).
enum BarScrollMotionStalls {
    /// How many frames of these draw a place set between two samples (re-recorded with set-events).
    static let unsampledDrawn = 1
    static let runs: [(name: String, gestures: [(name: String, frames: String)])] = [
        ("try 1", [
            ("slow drag down", #"""
12955.7667 off -62.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12955.7833 off -62.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12955.8000 off -62.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12955.8167 off -62.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12955.8333 off -62.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12955.8500 off -62.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12955.8890 off -62.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12955.9167 off -62.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12955.9333 off -62.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12955.9500 off -62.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12955.9667 off -62.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12955.9833 off -62.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12956.0968 off -62.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12956.1167 off -58.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12956.1333 off -53.7 trk 1 p 0.077 drawn 62.0 792.0 190.0 48.0 model 62.0 794.2 190.0 47.1 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12956.1798 off -44.7 trk 1 p 0.238 drawn 62.0 796.3 190.0 46.1 model 62.0 798.7 190.0 45.1 bar 804.7/0.54 anim 0  inset 82.0 host 113.6 86.5 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12956.2000 off -40.0 trk 1 p 0.321 drawn 62.0 801.0 190.0 44.1 model 62.0 801.0 190.0 44.1 bar 818.4/0.04 anim 0  inset 82.0 host 115.7 82.8 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12956.2167 off -30.7 trk 1 p 0.488 drawn 62.0 801.0 190.0 44.1 model 61.5 805.7 206.7 42.1 bar 818.4/0.04 anim 0  inset 82.0 host 115.7 82.8 1.00 wide 55.4 156.3 0.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.2598 off -21.3 trk 1 p 0.655 drawn 61.1 808.0 220.7 41.1 model 60.7 810.3 234.8 40.1 bar 838.9/0.00 anim 0  inset 82.0 host 145.0 77.1 1.00 wide 70.2 152.6 0.44 '￼ localhost' 'Not Secure — localhost' morph 0
12956.2833 off -11.7 trk 1 p 0.827 drawn 60.3 812.7 248.8 39.1 model 59.8 815.2 263.8 38.1 bar 852.5/0.00 anim 0  inset 82.0 host 170.2 73.4 0.74 wide 99.0 145.2 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.3000 off -7.0 trk 1 p 0.911 drawn 59.8 815.2 263.8 38.1 model 59.4 817.5 277.5 37.1 bar 859.9/0.00 anim 0  inset 82.0 host 183.1 71.4 0.42 wide 113.8 141.2 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.3167 off -2.3 trk 1 p 0.994 drawn 59.4 817.5 277.5 37.1 model 59.2 819.8 283.5 36.1 bar 866.7/0.00 anim 0  inset 82.0 host 194.6 69.5 0.13 wide 127.2 137.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.3333 off -2.3 trk 1 p 0.994 drawn 59.2 819.8 283.5 36.1 model 59.2 819.8 283.5 36.1 bar 873.5/0.00 anim 0  inset 82.0 host 199.6 67.6 0.00 wide 134.0 133.8 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.3500 off 7.0 trk 1 p 1.000 drawn 59.2 819.8 283.5 36.1 model 59.2 820.0 283.5 36.0 bar 873.5/0.00 anim 0  inset 82.0 host 199.6 67.6 0.00 wide 134.0 133.8 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.3667 off 7.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.3833 off 16.3 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.4000 off 21.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.4167 off 25.3 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.4333 off 29.7 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.4500 off 33.7 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.4667 off 33.7 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.4833 off 41.7 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.5000 off 45.3 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.5167 off 48.7 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.5333 off 48.7 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.5500 off 54.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.5667 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.5833 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.6000 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.6167 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.6333 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.6500 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.6667 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.6833 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.7000 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.7167 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.7333 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.7500 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.7667 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.7833 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.8000 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.8167 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.8333 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.8500 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.8667 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.8833 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.9000 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.9167 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.9333 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.9500 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.9667 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12956.9833 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.0000 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.0167 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.0333 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.0500 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.0667 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.0833 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.1000 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.1167 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.1333 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.1500 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.1667 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.1833 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.2000 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.2167 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.2333 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.2500 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.2667 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.2833 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.3000 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.3167 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.3333 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.3500 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.3667 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.3833 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.4000 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.4167 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.4333 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.4500 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.4667 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.4833 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.5000 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.5167 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.5333 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.5500 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.5667 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.5833 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.6000 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.6167 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.6333 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.6500 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.6667 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.6833 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.7000 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.7167 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.7333 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.7500 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.7667 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.7833 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.8181 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.8333 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.8500 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.8667 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.8833 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.9000 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.9167 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.9333 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.9500 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.9667 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12957.9833 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12958.0000 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12958.0167 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12958.0628 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12958.0833 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12958.1000 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12958.1167 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12958.1333 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
"""#),
            ("slow drag up", #"""
12959.0840 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12959.1000 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12959.1167 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12959.1333 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12959.1500 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12959.1667 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12959.1833 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12959.2000 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12959.2167 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12959.2333 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12959.2500 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12959.2667 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12959.3125 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12959.3333 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12959.3500 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12959.3667 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12959.3833 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12959.4000 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12959.4167 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12959.4333 off 50.7 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12959.4500 off 41.7 trk 1 p 0.839 drawn 59.2 820.0 283.5 36.0 model 59.8 815.5 265.8 37.9 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12959.5389 off 23.0 trk 1 p 0.506 drawn 59.8 815.5 265.8 37.9 model 61.4 806.2 209.7 41.9 bar 860.8/0.00 anim 0  inset 54.0 host 184.9 71.1 0.38 wide 115.9 140.7 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
12959.5667 off 13.3 trk 1 p 0.333 drawn 62.0 801.3 190.0 44.0 model 62.0 801.3 190.0 44.0 bar 819.3/0.00 anim 0  inset 54.0 host 115.8 82.5 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12959.5833 off 4.0 trk 1 p 0.167 drawn 62.0 801.3 190.0 44.0 model 62.0 796.7 190.0 46.0 bar 819.3/0.00 anim 0  inset 54.0 host 115.8 82.5 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12959.6000 off 4.0 trk 1 p 0.167 drawn 62.0 796.7 190.0 46.0 model 62.0 796.7 190.0 46.0 bar 805.7/0.50 anim 0  inset 54.0 host 113.8 86.2 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12959.6167 off -0.7 trk 1 p 0.083 drawn 62.0 796.7 190.0 46.0 model 62.0 794.3 190.0 47.0 bar 805.7/0.50 anim 0  inset 54.0 host 113.8 86.2 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12959.6333 off -9.7 trk 1 p 0.000 drawn 62.0 794.3 190.0 47.0 model 62.0 792.0 190.0 48.0 bar 798.8/0.75 anim 0  inset 54.0 host 112.9 88.1 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12959.6500 off -14.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12959.6667 off -14.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12959.6833 off -22.3 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12959.7000 off -22.3 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12959.7167 off -26.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12959.7333 off -32.3 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12959.7500 off -32.3 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12959.7667 off -35.3 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12959.7833 off -35.3 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12959.8000 off -35.3 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12959.8167 off -35.3 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12959.8333 off -35.3 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12959.8500 off -35.3 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12959.8667 off -35.3 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12959.8833 off -35.3 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12959.9000 off -35.3 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12959.9167 off -35.3 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12959.9333 off -35.3 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12959.9500 off -35.3 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12959.9667 off -35.3 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12959.9833 off -35.3 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.0000 off -35.3 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.0167 off -35.3 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.0333 off -35.3 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.0500 off -35.3 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.0667 off -35.3 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.0833 off -35.3 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.1000 off -35.3 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.1167 off -35.3 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.1333 off -35.3 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.1500 off -35.3 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.1667 off -35.3 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.1833 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.2000 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.2167 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.2333 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.2500 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.2667 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.2833 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.3000 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.3167 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.3333 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.3500 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.3667 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.3833 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.4000 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.4167 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.4333 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.4500 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.4667 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.4833 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.5000 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.5167 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.5333 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.5500 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.5667 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.5833 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.6000 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.6167 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.6333 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.6500 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.6667 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.6833 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.7000 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.7167 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.7333 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.7500 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.7667 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.7833 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.8000 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.8167 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.8333 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.8500 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.8667 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.8833 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.9000 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.9167 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.9333 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.9500 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.9667 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12960.9833 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12961.0000 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12961.0167 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12961.0333 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12961.0500 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12961.0667 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12961.0833 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12961.1000 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12961.1167 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12961.1333 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12961.1500 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
12961.1667 off -35.3 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
"""#),
        ]),
        ("try 2", [
            ("slow drag down", #"""
13136.2500 off -62.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13136.2667 off -62.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13136.2833 off -62.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13136.3000 off -62.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13136.3167 off -62.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13136.3333 off -62.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13136.3500 off -62.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13136.3667 off -62.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13136.3833 off -62.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13136.4000 off -62.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13136.4167 off -62.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13136.4333 off -62.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13136.4500 off -62.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13136.4667 off -62.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13136.4833 off -62.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13136.5000 off -62.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13136.5167 off -62.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13136.5333 off -62.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13136.5500 off -62.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13136.6017 off -62.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13136.6167 off -62.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13136.6333 off -62.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13136.6500 off -62.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13136.6667 off -62.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13136.6833 off -62.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13136.7000 off -58.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13136.7167 off -53.7 trk 1 p 0.077 drawn 62.0 792.0 190.0 48.0 model 62.0 794.2 190.0 47.1 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13136.7333 off -49.3 trk 1 p 0.155 drawn 62.0 794.2 190.0 47.1 model 62.0 796.3 190.0 46.1 bar 798.4/0.77 anim 0  inset 82.0 host 113.0 88.3 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13136.7500 off -44.7 trk 1 p 0.238 drawn 62.0 796.3 190.0 46.1 model 62.0 798.7 190.0 45.1 bar 804.7/0.54 anim 0  inset 82.0 host 113.6 86.5 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13136.7667 off -40.0 trk 1 p 0.321 drawn 62.0 798.7 190.0 45.1 model 62.0 801.0 190.0 44.1 bar 811.5/0.29 anim 0  inset 82.0 host 114.7 84.6 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13136.7833 off -35.7 trk 1 p 0.399 drawn 62.0 801.0 190.0 44.1 model 61.9 803.2 193.2 43.2 bar 818.4/0.04 anim 0  inset 82.0 host 115.7 82.8 1.00 wide 40.8 160.2 0.00 '￼ localhost' 'Not Secure — localhost' morph 0
13136.8000 off -30.7 trk 1 p 0.488 drawn 61.9 803.2 193.2 43.2 model 61.5 805.7 206.7 42.1 bar 824.7/0.00 anim 0  inset 82.0 host 119.4 81.0 1.00 wide 40.8 160.2 0.00 '￼ localhost' 'Not Secure — localhost' morph 0
13136.8167 off -26.0 trk 1 p 0.571 drawn 61.5 805.7 206.7 42.1 model 61.1 808.0 220.7 41.1 bar 832.0/0.00 anim 0  inset 82.0 host 132.1 79.0 1.00 wide 55.4 156.3 0.00 '￼ localhost' 'Not Secure — localhost' morph 0
13136.8333 off -21.3 trk 1 p 0.655 drawn 61.1 808.0 220.7 41.1 model 60.7 810.3 234.8 40.1 bar 838.9/0.00 anim 0  inset 82.0 host 145.0 77.1 1.00 wide 70.2 152.6 0.44 '￼ localhost' 'Not Secure — localhost' morph 0
13136.8500 off -16.7 trk 1 p 0.738 drawn 60.7 810.3 234.8 40.1 model 60.3 812.7 248.8 39.1 bar 845.7/0.00 anim 0  inset 82.0 host 157.8 75.3 1.00 wide 84.7 148.9 0.96 '￼ localhost' 'Not Secure — localhost' morph 0
13136.8667 off -11.7 trk 1 p 0.827 drawn 60.3 812.7 248.8 39.1 model 59.8 815.2 263.8 38.1 bar 852.5/0.00 anim 0  inset 82.0 host 170.2 73.4 0.74 wide 99.0 145.2 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13136.9000 off -7.0 trk 1 p 0.911 drawn 59.8 815.2 263.8 38.1 model 59.4 817.5 277.5 37.1 bar 859.9/0.00 anim 0  inset 82.0 host 183.1 71.4 0.42 wide 113.8 141.2 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13136.9167 off 2.3 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13136.9333 off 7.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13136.9500 off 11.7 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13136.9667 off 16.3 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13136.9833 off 25.3 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.0000 off 25.3 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.0167 off 29.7 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.0333 off 37.7 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.0500 off 37.7 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.0667 off 41.7 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.0833 off 45.3 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.1000 off 48.7 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.1167 off 51.7 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.1333 off 54.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.1500 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.1667 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.1833 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.2000 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.2167 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.2333 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.2500 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.2667 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.2833 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.3000 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.3167 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.3333 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.3500 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.3667 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.3833 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.4000 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.4167 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.4333 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.4500 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.4667 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.4833 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.5000 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.5167 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.5333 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.5500 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 82.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.5667 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.5833 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.6000 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.6167 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.6333 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.6500 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.6667 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.6833 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.7000 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.7167 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.7333 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.7500 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.7667 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.7833 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.8000 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.8167 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.8333 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.8500 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.8667 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.8833 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.9000 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.9167 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.9333 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.9500 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.9667 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13137.9833 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.0000 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.0167 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.0333 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.0500 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.0667 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.0833 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.1000 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.1167 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.1333 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.1500 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.1667 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.1833 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.2000 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.2167 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.2333 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.2500 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.2667 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.2833 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.3000 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.3167 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
"""#),
            ("slow drag up", #"""
13138.4667 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.4833 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.5000 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.5167 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.5333 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.5500 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.5667 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.5833 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.6000 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.6386 off 55.0 trk 0 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.6837 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.7000 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.7167 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.7333 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.7500 off 55.0 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.7667 off 50.3 trk 1 p 1.000 drawn 59.2 820.0 283.5 36.0 model 59.2 820.0 283.5 36.0 bar 874.0/0.00 anim 0  inset 54.0 host 199.7 67.5 0.00 wide 134.2 133.5 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.8117 off 41.7 trk 1 p 0.845 drawn 59.4 817.8 279.0 36.9 model 59.7 815.7 266.8 37.9 bar 867.6/0.00 anim 0  inset 54.0 host 195.9 69.2 0.10 wide 128.7 136.9 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.8333 off 37.0 trk 1 p 0.762 drawn 59.7 815.7 266.8 37.9 model 60.1 813.3 252.8 38.9 bar 861.3/0.00 anim 0  inset 54.0 host 185.6 71.0 0.36 wide 116.7 140.4 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.8500 off 32.3 trk 1 p 0.679 drawn 60.1 813.3 252.8 38.9 model 60.6 811.0 238.8 39.9 bar 854.5/0.00 anim 0  inset 54.0 host 173.6 72.9 0.66 wide 102.9 144.1 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.8667 off 27.7 trk 1 p 0.595 drawn 60.6 811.0 238.8 39.9 model 61.0 808.7 224.7 40.9 bar 847.6/0.00 anim 0  inset 54.0 host 161.2 74.7 0.96 wide 88.7 147.8 1.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.8833 off 18.3 trk 1 p 0.429 drawn 61.0 808.7 224.7 40.9 model 61.8 804.0 196.9 42.9 bar 840.8/0.00 anim 0  inset 54.0 host 148.7 76.6 1.00 wide 74.4 151.5 0.66 '￼ localhost' 'Not Secure — localhost' morph 0
13138.9000 off 13.7 trk 1 p 0.345 drawn 61.8 804.0 196.9 42.9 model 62.0 801.7 190.1 43.9 bar 827.1/0.00 anim 0  inset 54.0 host 123.0 80.4 1.00 wide 45.0 158.9 0.00 '￼ localhost' 'Not Secure — localhost' morph 0
13138.9167 off 8.7 trk 1 p 0.256 drawn 62.0 801.7 190.1 43.9 model 62.0 799.2 190.0 44.9 bar 820.3/0.00 anim 0  inset 54.0 host 116.0 82.2 0.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13138.9333 off 8.7 trk 1 p 0.256 drawn 62.0 799.2 190.0 44.9 model 62.0 799.2 190.0 44.9 bar 813.0/0.23 anim 0  inset 54.0 host 114.7 84.2 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13138.9500 off 4.0 trk 1 p 0.173 drawn 62.0 799.2 190.0 44.9 model 62.0 796.8 190.0 45.9 bar 813.0/0.23 anim 0  inset 54.0 host 114.7 84.2 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13138.9667 off -0.7 trk 1 p 0.089 drawn 62.0 796.8 190.0 45.9 model 62.0 794.5 190.0 46.9 bar 806.1/0.48 anim 0  inset 54.0 host 114.0 86.1 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13138.9833 off -5.3 trk 1 p 0.006 drawn 62.0 794.5 190.0 46.9 model 62.0 792.2 190.0 47.9 bar 799.3/0.73 anim 0  inset 54.0 host 113.2 88.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.0000 off -10.0 trk 1 p 0.000 drawn 62.0 792.2 190.0 47.9 model 62.0 792.0 190.0 48.0 bar 792.5/0.98 anim 0  inset 54.0 host 111.9 89.9 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.0167 off -14.3 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.0333 off -18.7 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.0500 off -27.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.0667 off -27.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.0833 off -30.7 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.1000 off -34.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.1167 off -37.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.1333 off -39.7 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.1500 off -40.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.1667 off -40.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.1833 off -40.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.2000 off -40.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.2167 off -40.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.2333 off -40.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.2500 off -40.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.2667 off -40.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.2833 off -40.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.3000 off -40.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.3167 off -40.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.3333 off -40.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.3500 off -40.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.3667 off -40.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.3833 off -40.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.4000 off -40.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.4167 off -40.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.4333 off -40.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.4500 off -40.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.4667 off -40.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.4833 off -40.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.5000 off -40.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.5167 off -40.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.5333 off -40.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.5500 off -40.0 trk 1 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 54.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.5667 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.5833 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.6000 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.6167 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.6333 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.6500 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.6667 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.6833 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.7000 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.7167 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.7333 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.7500 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.7667 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.7833 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.8000 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.8167 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.8333 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.8500 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.8667 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.8833 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.9000 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.9167 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.9333 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.9500 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.9667 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13139.9833 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13140.0000 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13140.0167 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13140.0333 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13140.0500 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13140.0667 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13140.0833 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13140.1000 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13140.1167 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13140.1333 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13140.1500 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13140.1667 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13140.1833 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13140.2000 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13140.2167 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13140.2333 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13140.2500 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13140.2667 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13140.2833 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13140.3000 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13140.3167 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13140.3333 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13140.3500 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13140.3667 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13140.3833 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13140.4000 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13140.4167 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13140.4333 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13140.4500 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
13140.4667 off -40.0 trk 0 p 0.000 drawn 62.0 792.0 190.0 48.0 model 62.0 792.0 190.0 48.0 bar 792.0/1.00 anim 0  inset 82.0 host 112.0 90.0 1.00 wide 0.0 0.0 0.00 '￼ localhost' '' morph 0
"""#),
        ]),
    ]
}
