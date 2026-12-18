package com.oscuru.app

import android.app.Activity
import android.content.Context
import androidx.credentials.CredentialManager
import androidx.credentials.CustomCredential
import androidx.credentials.GetCredentialRequest
import androidx.credentials.exceptions.GetCredentialCancellationException
import androidx.credentials.exceptions.GetCredentialException
import androidx.credentials.exceptions.NoCredentialException
import androidx.compose.runtime.mutableStateMapOf
import com.android.billingclient.api.BillingClient
import com.android.billingclient.api.BillingClientStateListener
import com.android.billingclient.api.BillingFlowParams
import com.android.billingclient.api.BillingResult
import com.android.billingclient.api.ConsumeParams
import com.android.billingclient.api.PendingPurchasesParams
import com.android.billingclient.api.ProductDetails
import com.android.billingclient.api.Purchase
import com.android.billingclient.api.QueryProductDetailsParams
import com.android.billingclient.api.QueryPurchasesParams
import com.android.billingclient.api.consumePurchase
import com.android.billingclient.api.queryProductDetails
import com.android.billingclient.api.queryPurchasesAsync
import com.google.android.libraries.identity.googleid.GetGoogleIdOption
import com.google.android.libraries.identity.googleid.GetSignInWithGoogleOption
import com.google.android.libraries.identity.googleid.GoogleIdTokenCredential
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.io.BufferedReader
import java.io.InputStreamReader
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest
import kotlin.coroutines.resume

/**
 * What the shared Swift asks of Android and waits for (OscuruAndroid/HostCalls.swift): HTTP to
 * Oscuru's server through Android's own client, Sign in with Google (Credential Manager), and credit
 * packs on Google Play (Play Billing). Each call names itself in JSON; each reply goes back to the same
 * id, the last one marked `"last": true`, or one with `"error"`.
 */
object Host {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
    private val running = HashMap<Int, Job>()
    private lateinit var context: Context

    /** The activity on screen: Google's sign-in sheet and Play's purchase sheet open over it. */
    var activity: Activity? = null

    /** Each pack's price on Google Play, as Play shows it, by product ID; filled once Play answers. */
    val prices = mutableStateMapOf<String, String>()

    fun start(context: Context) {
        this.context = context.applicationContext
    }

    private fun reply(id: Int, json: JSONObject, body: ByteArray? = null) = Oscuru.reply(id, json.toString().toByteArray(), body)
    private fun last(id: Int, json: JSONObject = JSONObject(), body: ByteArray? = null) = reply(id, json.put("last", true), body)
    private fun fail(id: Int, message: String, cancelled: Boolean = false) =
        reply(id, JSONObject().put("error", message).put("cancelled", cancelled))

    /** A call from Swift, on the main thread. */
    fun call(id: Int, json: JSONObject, body: ByteArray?) {
        when (json.optString("call")) {
            "cancel" -> running.remove(json.optInt("id"))?.cancel()
            else -> {
                val job = scope.launch {
                    try {
                        when (json.optString("call")) {
                            "http" -> http(id, json, body)
                            "signIn" -> signIn(id, json.optBoolean("interactive"))
                            "buy" -> buy(id, json.getString("product"), json.getString("account"))
                            "consume" -> consume(id, json.getString("token"))
                            "purchases" -> purchases(id)
                            else -> fail(id, "Android does not know the call ${json.optString("call")}")
                        }
                    } catch (e: kotlinx.coroutines.CancellationException) {
                        throw e
                    } catch (e: Exception) {
                        fail(id, e.message ?: e.toString())
                    } finally {
                        running.remove(id)
                    }
                }
                if (job.isActive) running[id] = job
            }
        }
    }

    // MARK: HTTP

    private suspend fun http(id: Int, json: JSONObject, body: ByteArray?) = withContext(Dispatchers.IO) {
        val connection = URL(json.getString("url")).openConnection() as HttpURLConnection
        try {
            connection.requestMethod = json.optString("method", "GET")
            connection.connectTimeout = 30_000
            // No limit on how long the model may take: only the person stops it.
            connection.readTimeout = 0
            json.optJSONObject("headers")?.let { headers -> headers.keys().forEach { connection.setRequestProperty(it, headers.getString(it)) } }
            if (body != null) {
                connection.doOutput = true
                connection.setFixedLengthStreamingMode(body.size)
                connection.outputStream.use { it.write(body) }
            }
            val status = connection.responseCode
            val input = (if (status >= 400) connection.errorStream else connection.inputStream) ?: java.io.ByteArrayInputStream(ByteArray(0))
            if (json.optBoolean("stream")) {
                withContext(Dispatchers.Main) { reply(id, JSONObject().put("status", status)) }
                BufferedReader(InputStreamReader(input, Charsets.UTF_8)).use { lines ->
                    while (true) {
                        val line = lines.readLine() ?: break
                        withContext(Dispatchers.Main) { reply(id, JSONObject().put("line", line)) }
                    }
                }
                withContext(Dispatchers.Main) { last(id) }
            } else {
                val bytes = input.use { it.readBytes() }
                withContext(Dispatchers.Main) { last(id, JSONObject().put("status", status), bytes) }
            }
        } finally {
            connection.disconnect()
        }
    }

    // MARK: Sign in with Google

    private suspend fun signIn(id: Int, interactive: Boolean) {
        val client = BuildConfig.GOOGLE_CLIENT_ID
        if (client.isEmpty()) return fail(id, "Signing in with Google isn't set up in this build of Oscuru.")
        val activity = activity ?: return fail(id, "Oscuru isn't on screen.")
        // The button's sheet when the person asks; otherwise an account they already let Oscuru use, without asking.
        val option = if (interactive) {
            GetSignInWithGoogleOption.Builder(client).build()
        } else {
            GetGoogleIdOption.Builder().setServerClientId(client).setFilterByAuthorizedAccounts(true).setAutoSelectEnabled(true).build()
        }
        try {
            val result = CredentialManager.create(activity).getCredential(activity, GetCredentialRequest.Builder().addCredentialOption(option).build())
            val credential = result.credential
            if (credential is CustomCredential && credential.type == GoogleIdTokenCredential.TYPE_GOOGLE_ID_TOKEN_CREDENTIAL) {
                last(id, JSONObject().put("idToken", GoogleIdTokenCredential.createFrom(credential.data).idToken))
            } else {
                fail(id, "Google sent something other than a sign-in.")
            }
        } catch (e: GetCredentialCancellationException) {
            fail(id, "Signing in was cancelled.", cancelled = true)
        } catch (e: NoCredentialException) {
            fail(id, if (interactive) "There's no Google account on this phone to sign in with." else "Not signed in yet.")
        } catch (e: GetCredentialException) {
            fail(id, e.message ?: "Google could not sign you in.")
        }
    }

    // MARK: Google Play

    private var billing: BillingClient? = null
    /** The purchase sheet open now, and what it bought. */
    private var buying: CompletableDeferred<Pair<BillingResult, List<Purchase>?>>? = null
    /** Swift's listener for purchases that arrive on their own (a pending one paid, one bought before and not consumed). */
    private var listener: Int? = null

    private suspend fun play(): BillingClient {
        billing?.takeIf { it.isReady }?.let { return it }
        val client = billing ?: BillingClient.newBuilder(context)
            .setListener { result, purchases ->
                val sheet = buying
                if (sheet != null && !sheet.isCompleted) {
                    sheet.complete(result to purchases)
                } else if (result.responseCode == BillingClient.BillingResponseCode.OK) {
                    purchases?.forEach(::handOver)
                }
            }
            .enablePendingPurchases(PendingPurchasesParams.newBuilder().enableOneTimeProducts().build())
            .enableAutoServiceReconnection()
            .build()
            .also { billing = it }
        val connected = suspendCancellableCoroutine { done ->
            client.startConnection(object : BillingClientStateListener {
                override fun onBillingSetupFinished(result: BillingResult) {
                    if (done.isActive) done.resume(result)
                }
                override fun onBillingServiceDisconnected() {}
            })
        }
        if (connected.responseCode != BillingClient.BillingResponseCode.OK) error("Google Play isn't available: ${connected.debugMessage}")
        return client
    }

    private suspend fun details(products: List<String>): List<ProductDetails> {
        val params = QueryProductDetailsParams.newBuilder().setProductList(
            products.map { QueryProductDetailsParams.Product.newBuilder().setProductId(it).setProductType(BillingClient.ProductType.INAPP).build() },
        ).build()
        val result = play().queryProductDetails(params)
        val list = result.productDetailsList ?: emptyList()
        list.forEach { details -> details.oneTimePurchaseOfferDetails?.formattedPrice?.let { prices[details.productId] = it } }
        return list
    }

    /** The packs' prices, for the credits screen. */
    fun loadPrices(products: List<String>) {
        if (products.isEmpty() || products.all { it in prices }) return
        scope.launch { runCatching { details(products) } }
    }

    /** The account as the app names it to Play: its SHA-256, as the server checks (server/src/google.ts). */
    private fun obfuscated(account: String): String =
        MessageDigest.getInstance("SHA-256").digest(account.toByteArray()).joinToString("") { "%02x".format(it) }

    private suspend fun buy(id: Int, product: String, account: String) {
        val activity = activity ?: return fail(id, "Oscuru isn't on screen.")
        val details = details(listOf(product)).firstOrNull() ?: return fail(id, "Google Play doesn't sell this pack.")
        val flow = BillingFlowParams.newBuilder()
            .setProductDetailsParamsList(listOf(BillingFlowParams.ProductDetailsParams.newBuilder().setProductDetails(details).build()))
            .setObfuscatedAccountId(obfuscated(account))
            .build()
        val sheet = CompletableDeferred<Pair<BillingResult, List<Purchase>?>>()
        buying = sheet
        val launched = play().launchBillingFlow(activity, flow)
        if (launched.responseCode != BillingClient.BillingResponseCode.OK) {
            buying = null
            return fail(id, launched.debugMessage.ifEmpty { "Google Play couldn't open the purchase." })
        }
        val (result, purchases) = sheet.await()
        buying = null
        when (result.responseCode) {
            BillingClient.BillingResponseCode.OK -> {
                val purchase = purchases?.firstOrNull { product in it.products } ?: return fail(id, "Google Play sent no purchase.")
                purchases.filter { it !== purchase }.forEach(::handOver)
                if (purchase.purchaseState == Purchase.PurchaseState.PURCHASED) {
                    last(id, JSONObject().put("outcome", "purchased").put("product", product).put("token", purchase.purchaseToken))
                } else {
                    last(id, JSONObject().put("outcome", "pending"))
                }
            }
            BillingClient.BillingResponseCode.USER_CANCELED -> fail(id, "Cancelled.", cancelled = true)
            BillingClient.BillingResponseCode.ITEM_ALREADY_OWNED -> {
                // Bought before and not yet counted: handed over now, as at launch.
                queryUnconsumed()
                last(id, JSONObject().put("outcome", "pending"))
            }
            else -> fail(id, result.debugMessage.ifEmpty { "Google Play couldn't complete the purchase." })
        }
    }

    private suspend fun consume(id: Int, token: String) {
        play().consumePurchase(ConsumeParams.newBuilder().setPurchaseToken(token).build())
        last(id)
    }

    /** Purchases for Swift to deliver: those paid and not yet consumed now, and any that arrive later. */
    private suspend fun purchases(id: Int) {
        listener = id
        queryUnconsumed()
    }

    private suspend fun queryUnconsumed() {
        val result = play().queryPurchasesAsync(QueryPurchasesParams.newBuilder().setProductType(BillingClient.ProductType.INAPP).build())
        result.purchasesList.forEach(::handOver)
    }

    private fun handOver(purchase: Purchase) {
        val id = listener ?: return
        if (purchase.purchaseState != Purchase.PurchaseState.PURCHASED) return
        purchase.products.forEach { product ->
            reply(id, JSONObject().put("product", product).put("token", purchase.purchaseToken))
        }
    }
}
