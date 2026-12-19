plugins {
    id("com.android.asset-pack")
}

// SAM 3.1 for masks, as LiteRT files (Masks.kt reads them as sam31/<file>): installed with the app,
// as the iPhone app bundles its models. ../scripts/fetch-models.sh --android puts them in
// src/main/assets/sam31 (not in git).
assetPack {
    packName.set("masks")
    dynamicDelivery {
        deliveryType.set("install-time")
    }
}
