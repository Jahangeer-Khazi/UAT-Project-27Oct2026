/**
 * @description  Downloads the combined PDF of a DocuSign envelope (all documents with the pre-filled values)
 *               and saves it as a file in the PRIVATE Files library of the user who clicked Download
 *               (it is NOT attached to the Case, so it does not appear in the Case Files / "Docusign Documents" tab).
 *               The LWC then downloads it to the user's computer, and DocuSignPackCleanupJob deletes this one file
 *               CLEANUP_DELAY_MINUTES minutes later.
 *               Runs as a Queueable because the pack can be larger than the synchronous callout response limit (6 MB);
 *               asynchronous Apex allows a 12 MB callout response.
 *               Started from EmbeddedSigningController.startPackDownload (LWC lWC04_TestDocuSignEmbeddedSigning).
 *               Requires: the Docusign_eSign Named Credential, and the running user must have access to its
 *               external credential principal (permission set "Named Credentials For Docusing Demo").
 */
public without sharing class DocuSignPackDownloadJob implements Queueable, Database.AllowsCallouts {

    public static final String FILE_TITLE_PREFIX   = 'Downloaded Complete Loan Pdf - ';
    public static final String ERROR_ACTION_PREFIX = 'DocuSign Pack Download ';
    // The downloaded file is deleted this many minutes after it is created (0-10 allowed by System.enqueueJob).
    public static final Integer CLEANUP_DELAY_MINUTES = 5;

    private final Id caseId;
    private final String envelopeId;

    public DocuSignPackDownloadJob(Id caseId, String envelopeId) {
        this.caseId = caseId;
        this.envelopeId = envelopeId;
    }

    public void execute(QueueableContext context) {
        Id jobId = context.getJobId();
        String endpoint = 'callout:Docusign_eSign/restapi/v2.1/accounts/' + System.Label.DocuSign_AccountId
                        + '/envelopes/' + envelopeId + '/documents/combined';
        HttpResponse res;
        try {
            HttpRequest req = new HttpRequest();
            req.setEndpoint(endpoint);
            req.setMethod('GET');
            req.setTimeout(120000);
            res = new Http().send(req);

            if (res.getStatusCode() != 200) {
                throw new PackDownloadException('DocuSign returned ' + res.getStatusCode() + ': ' + res.getBody());
            }

            String title = FILE_TITLE_PREFIX + envelopeId + ' - ' + Datetime.now().format('yyyy-MM-dd HH-mm-ss');
            // No FirstPublishLocationId: the file goes to the running user's private library, not to the Case.
            ContentVersion cv = new ContentVersion(
                Title        = title,
                PathOnClient = title + '.pdf',
                VersionData  = res.getBodyAsBlob(),
                Description  = 'DocuSign loan pack (envelope ' + envelopeId + '), downloaded by job ' + jobId
                             + '. Deleted automatically after ' + CLEANUP_DELAY_MINUTES + ' minutes.'
            );
            insert cv;

            // Schedule the deletion of THIS file only (by its ContentDocumentId).
            // Chained Queueables cannot run in Apex tests, so the scheduling is skipped there.
            Id contentDocumentId = [SELECT ContentDocumentId FROM ContentVersion WHERE Id = :cv.Id].ContentDocumentId;
            if (!Test.isRunningTest()) {
                System.enqueueJob(new DocuSignPackCleanupJob(contentDocumentId, caseId), CLEANUP_DELAY_MINUTES);
            }
        } catch (Exception e) {
            // Log the failure on the Case; the LWC reads this record (by Action__c) to show the error message.
            Case c = [SELECT Id, Customer_CIF__c, AccountId, Type FROM Case WHERE Id = :caseId LIMIT 1];
            insert SM001_ApiCalls.setSystemAction(
                'envelopeId: ' + envelopeId,
                e.getMessage(),
                endpoint, 'GET',
                c.Id, c.Customer_CIF__c, c.AccountId,
                res != null ? res.getStatusCode() : null,
                ERROR_ACTION_PREFIX + jobId,
                c.Type
            );
        }
    }

    public class PackDownloadException extends Exception {}
}