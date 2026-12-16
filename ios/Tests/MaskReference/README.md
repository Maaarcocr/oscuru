# Mask reference photos

The photos every `Finder` (the models behind subject, people, sky and object masks) is scored on,
with masks people drew of what is in them: `FinderReference` reads them, `MaskScore` scores a
finder's mattes against them. Vision is scored on them on macOS (`VisionFinderTests`), the ONNX
models on Linux (`ONNXFinderTests`); a finder replaces another only when it scores as well.

- 56 photos, 512 pixels on the long side (PNG, sRGB), from the COCO 2017 validation set
  (cocodataset.org), each chosen only where its Flickr licence allows changing and sharing it:
  54 CC BY 2.0, 2 No known copyright restrictions (Flickr Commons). Each was scaled down from COCO's copy; nothing else was changed.
- Masks (8-bit grey PNG, 255 inside, same size as the photo) from COCO's panoptic annotations
  (CC BY 4.0, the COCO Consortium), scaled with their photo:
  - `-people`: every person; `-sky`: the sky. Every photo has a truth for both: a photo without
    the file has none, and a finder should find none there.
  - `-subject`: on 18 photos with one clear main subject, that thing.
  - `-object-N`: a thing to tap (65 in all): the tap is the point deepest inside it;
    where another thing touches it, an excluded point is the deepest inside that one.
- Chosen as follows: photos with people covering at least 6% (no crowds), with sky covering at
  least 8%, or with one thing covering at least 12% and no other above 2%; drawn at random, then
  looked over by eye, leaving out photos whose truth is unclear (a photograph of a photograph, a
  sky seen in a mirror).
- COCO's masks are polygons: hair and fine edges are drawn coarsely. `MaskScore` counts an edge
  as found within a hundredth of the picture's diagonal for that reason; scores are for comparing
  finders, not a measure of perfection.

`manifest.json` lists each photo with its source, licence, masks and taps (points are fractions of
the picture from its top-left corner).

| Photo | Source on Flickr | Licence |
| --- | --- | --- |
| `coco-000000000885.png` | [9639200419_ee41490b2a_z.jpg](http://farm4.staticflickr.com/3715/9639200419_ee41490b2a_z.jpg) | CC BY 2.0 |
| `coco-000000054931.png` | [9707884793_36195de2b5_z.jpg](http://farm4.staticflickr.com/3707/9707884793_36195de2b5_z.jpg) | CC BY 2.0 |
| `coco-000000056545.png` | [9470927378_921b919b7e_z.jpg](http://farm3.staticflickr.com/2894/9470927378_921b919b7e_z.jpg) | CC BY 2.0 |
| `coco-000000084477.png` | [7897786544_4e902801e3_z.jpg](http://farm9.staticflickr.com/8454/7897786544_4e902801e3_z.jpg) | CC BY 2.0 |
| `coco-000000085772.png` | [5724188680_6c2980c45e_z.jpg](http://farm6.staticflickr.com/5206/5724188680_6c2980c45e_z.jpg) | CC BY 2.0 |
| `coco-000000090891.png` | [5938772497_5a89d3ec7c_z.jpg](http://farm7.staticflickr.com/6145/5938772497_5a89d3ec7c_z.jpg) | CC BY 2.0 |
| `coco-000000096549.png` | [8622452992_833365e25c_z.jpg](http://farm9.staticflickr.com/8265/8622452992_833365e25c_z.jpg) | CC BY 2.0 |
| `coco-000000130586.png` | [3392836274_5d866f582b_z.jpg](http://farm4.staticflickr.com/3587/3392836274_5d866f582b_z.jpg) | CC BY 2.0 |
| `coco-000000134856.png` | [540238894_b0becf48b3_z.jpg](http://farm2.staticflickr.com/1169/540238894_b0becf48b3_z.jpg) | CC BY 2.0 |
| `coco-000000136915.png` | [3402056386_bac84cf09b_z.jpg](http://farm4.staticflickr.com/3467/3402056386_bac84cf09b_z.jpg) | CC BY 2.0 |
| `coco-000000154000.png` | [7345318588_d85c0761a3_z.jpg](http://farm8.staticflickr.com/7098/7345318588_d85c0761a3_z.jpg) | CC BY 2.0 |
| `coco-000000163155.png` | [6277328008_142760d74c_z.jpg](http://farm7.staticflickr.com/6239/6277328008_142760d74c_z.jpg) | CC BY 2.0 |
| `coco-000000167902.png` | [3682650179_e990e0cdf7_z.jpg](http://farm4.staticflickr.com/3582/3682650179_e990e0cdf7_z.jpg) | CC BY 2.0 |
| `coco-000000170099.png` | [1812763231_06381c802c_z.jpg](http://farm3.staticflickr.com/2280/1812763231_06381c802c_z.jpg) | CC BY 2.0 |
| `coco-000000183500.png` | [6872556356_e60411dca8_z.jpg](http://farm8.staticflickr.com/7038/6872556356_e60411dca8_z.jpg) | CC BY 2.0 |
| `coco-000000188592.png` | [8185288357_5c7d3840ae_z.jpg](http://farm9.staticflickr.com/8061/8185288357_5c7d3840ae_z.jpg) | CC BY 2.0 |
| `coco-000000196759.png` | [9356649003_5cf8fb57b3_z.jpg](http://farm8.staticflickr.com/7324/9356649003_5cf8fb57b3_z.jpg) | CC BY 2.0 |
| `coco-000000230362.png` | [10326362663_c59dffe12b_z.jpg](http://farm8.staticflickr.com/7441/10326362663_c59dffe12b_z.jpg) | CC BY 2.0 |
| `coco-000000234607.png` | [559863781_93c23c76d0_z.jpg](http://farm2.staticflickr.com/1437/559863781_93c23c76d0_z.jpg) | CC BY 2.0 |
| `coco-000000248752.png` | [3817943990_7969c218e9_z.jpg](http://farm3.staticflickr.com/2548/3817943990_7969c218e9_z.jpg) | CC BY 2.0 |
| `coco-000000261888.png` | [4918743472_0b684750c4_z.jpg](http://farm5.staticflickr.com/4079/4918743472_0b684750c4_z.jpg) | CC BY 2.0 |
| `coco-000000263969.png` | [8735597371_053c077264_z.jpg](http://farm8.staticflickr.com/7307/8735597371_053c077264_z.jpg) | CC BY 2.0 |
| `coco-000000269314.png` | [3178700644_5c55c28a4c_z.jpg](http://farm4.staticflickr.com/3492/3178700644_5c55c28a4c_z.jpg) | CC BY 2.0 |
| `coco-000000270705.png` | [6009338149_c4084ec013_z.jpg](http://farm7.staticflickr.com/6024/6009338149_c4084ec013_z.jpg) | CC BY 2.0 |
| `coco-000000270908.png` | [3875628760_a9c353f71a_z.jpg](http://farm4.staticflickr.com/3474/3875628760_a9c353f71a_z.jpg) | CC BY 2.0 |
| `coco-000000274219.png` | [8143525766_b2ccbd2728_z.jpg](http://farm9.staticflickr.com/8471/8143525766_b2ccbd2728_z.jpg) | No known copyright restrictions (Flickr Commons) |
| `coco-000000283520.png` | [4509187424_dcc08316ed_z.jpg](http://farm5.staticflickr.com/4002/4509187424_dcc08316ed_z.jpg) | CC BY 2.0 |
| `coco-000000313588.png` | [8253725562_84e76ed5e9_z.jpg](http://farm9.staticflickr.com/8209/8253725562_84e76ed5e9_z.jpg) | CC BY 2.0 |
| `coco-000000326128.png` | [2277537216_e2ddde599b_z.jpg](http://farm3.staticflickr.com/2176/2277537216_e2ddde599b_z.jpg) | CC BY 2.0 |
| `coco-000000328238.png` | [195124056_e466628448_z.jpg](http://farm1.staticflickr.com/72/195124056_e466628448_z.jpg) | CC BY 2.0 |
| `coco-000000331075.png` | [9178299324_d12a3582e0_z.jpg](http://farm4.staticflickr.com/3790/9178299324_d12a3582e0_z.jpg) | CC BY 2.0 |
| `coco-000000345261.png` | [3213959630_fe4b76a727_z.jpg](http://farm4.staticflickr.com/3535/3213959630_fe4b76a727_z.jpg) | CC BY 2.0 |
| `coco-000000352760.png` | [7885970872_9b4c310757_z.jpg](http://farm9.staticflickr.com/8290/7885970872_9b4c310757_z.jpg) | CC BY 2.0 |
| `coco-000000358195.png` | [4222767499_919d266f71_z.jpg](http://farm3.staticflickr.com/2749/4222767499_919d266f71_z.jpg) | CC BY 2.0 |
| `coco-000000365655.png` | [9708425604_ea76a33375_z.jpg](http://farm4.staticflickr.com/3788/9708425604_ea76a33375_z.jpg) | CC BY 2.0 |
| `coco-000000367818.png` | [9711101074_12b299b7d3_z.jpg](http://farm8.staticflickr.com/7395/9711101074_12b299b7d3_z.jpg) | CC BY 2.0 |
| `coco-000000374369.png` | [8349316842_0d6dd5fdbf_z.jpg](http://farm9.staticflickr.com/8228/8349316842_0d6dd5fdbf_z.jpg) | CC BY 2.0 |
| `coco-000000400803.png` | [4611657921_86a8cab295_z.jpg](http://farm2.staticflickr.com/1153/4611657921_86a8cab295_z.jpg) | CC BY 2.0 |
| `coco-000000407002.png` | [6842071389_bd9154b1e1_z.jpg](http://farm8.staticflickr.com/7156/6842071389_bd9154b1e1_z.jpg) | CC BY 2.0 |
| `coco-000000410712.png` | [5604256830_b3d1d096cc_z.jpg](http://farm6.staticflickr.com/5222/5604256830_b3d1d096cc_z.jpg) | CC BY 2.0 |
| `coco-000000433515.png` | [4510111045_c62aaeb98a_z.jpg](http://farm5.staticflickr.com/4047/4510111045_c62aaeb98a_z.jpg) | CC BY 2.0 |
| `coco-000000440507.png` | [81948760_02d1403c1f_z.jpg](http://farm1.staticflickr.com/38/81948760_02d1403c1f_z.jpg) | CC BY 2.0 |
| `coco-000000442456.png` | [8602459939_be3c670999_z.jpg](http://farm9.staticflickr.com/8264/8602459939_be3c670999_z.jpg) | CC BY 2.0 |
| `coco-000000463037.png` | [5601865726_2e1a8966e9_z.jpg](http://farm6.staticflickr.com/5228/5601865726_2e1a8966e9_z.jpg) | CC BY 2.0 |
| `coco-000000490413.png` | [7228076248_0a54e97446_z.jpg](http://farm9.staticflickr.com/8010/7228076248_0a54e97446_z.jpg) | CC BY 2.0 |
| `coco-000000490470.png` | [6581099761_42d4fb4197_z.jpg](http://farm8.staticflickr.com/7026/6581099761_42d4fb4197_z.jpg) | CC BY 2.0 |
| `coco-000000492282.png` | [2567250393_eb51096d65_z.jpg](http://farm4.staticflickr.com/3086/2567250393_eb51096d65_z.jpg) | CC BY 2.0 |
| `coco-000000516173.png` | [4390072668_db704274f8_z.jpg](http://farm5.staticflickr.com/4026/4390072668_db704274f8_z.jpg) | CC BY 2.0 |
| `coco-000000519522.png` | [7014010645_8b20027f68_z.jpg](http://farm8.staticflickr.com/7127/7014010645_8b20027f68_z.jpg) | CC BY 2.0 |
| `coco-000000538364.png` | [7933423348_c30bd9bd4e_z.jpg](http://farm9.staticflickr.com/8042/7933423348_c30bd9bd4e_z.jpg) | CC BY 2.0 |
| `coco-000000552902.png` | [8603855827_320e7fbb3c_z.jpg](http://farm9.staticflickr.com/8538/8603855827_320e7fbb3c_z.jpg) | CC BY 2.0 |
| `coco-000000553094.png` | [6900911875_109313c9a8_z.jpg](http://farm8.staticflickr.com/7206/6900911875_109313c9a8_z.jpg) | CC BY 2.0 |
| `coco-000000558073.png` | [208357409_c000a120af_z.jpg](http://farm1.staticflickr.com/90/208357409_c000a120af_z.jpg) | CC BY 2.0 |
| `coco-000000560880.png` | [4603281590_fbf40d4e92_z.jpg](http://farm4.staticflickr.com/3544/4603281590_fbf40d4e92_z.jpg) | No known copyright restrictions (Flickr Commons) |
| `coco-000000566758.png` | [8369612010_fc2424973c_z.jpg](http://farm9.staticflickr.com/8476/8369612010_fc2424973c_z.jpg) | CC BY 2.0 |
| `coco-000000576566.png` | [3412884049_337839d219_z.jpg](http://farm4.staticflickr.com/3381/3412884049_337839d219_z.jpg) | CC BY 2.0 |
