@isTest
private class DocuSignPackDownloadJobTest {

    private static final String ENVELOPE_ID = '0ade2791-774f-8cbe-819a-5d5b13ca05be';

    @testSetup
    static void makeData() {
        Id rtId = Schema.SObjectType.Case.getRecordTypeInfosByDeveloperName().get('LoanFinanceServiceRequest').getRecordTypeId();
        Account acc = (Account) TestDataFactory.createSObject(
            new Account(CIF__pc = '123456', CustomerStatus__c = null, Subscription_Model__pc = 'ila',
                        Archived__pc = false, Region_Flag__pc = 'Bahrain'),
            'TestFactoryDefaults.AccountDefaults', true);
        acc = [SELECT Id, PersonContactId FROM Account WHERE Id = :acc.Id];
        TestDataFactory.createSObject(
            new Case(RecordTypeId = rtId, ContactId = acc.PersonContactId, AccountId = acc.Id, Case_Model__c = 'ila'),
            'TestFactoryDefaults.CaseDefaults', true);
    }

    private class DocuSignPdfMock implements HttpCalloutMock {
        private Integer statusCode;
        DocuSignPdfMock(Integer statusCode) { this.statusCode = statusCode; }
        public HttpResponse respond(HttpRequest req) {
            HttpResponse res = new HttpResponse();
            res.setStatusCode(statusCode);
            if (statusCode == 200) {
                res.setHeader('Content-Type', 'application/pdf');
                res.setBodyAsBlob(Blob.valueOf('%PDF-1.4 test pack'));
            } else {
                res.setBody('{"errorCode":"AUTHORIZATION_INVALID_TOKEN","message":"The access token provided is expired, revoked or malformed."}');
            }
            return res;
        }
    }

    private static Case getCase() {
        return [SELECT Id FROM Case LIMIT 1];
    }

    @isTest
    static void jobSavesPackToUserLibraryNotCase() {
        Case c = getCase();
        Test.setMock(HttpCalloutMock.class, new DocuSignPdfMock(200));

        Test.startTest();
        Id jobId = System.enqueueJob(new DocuSignPackDownloadJob(c.Id, ENVELOPE_ID));
        Test.stopTest();

        System.assertEquals(0, [SELECT COUNT() FROM ContentDocumentLink WHERE LinkedEntityId = :c.Id],
            'The pack must not be attached to the Case');
        List<ContentVersion> versions = [SELECT Title, CreatedById FROM ContentVersion
                                         WHERE Title LIKE :(DocuSignPackDownloadJob.FILE_TITLE_PREFIX + ENVELOPE_ID + '%')];
        System.assertEquals(1, versions.size(), 'The pack should be saved to the user\'s library');
        System.assertEquals(UserInfo.getUserId(), versions[0].CreatedById);

        Map<String, Object> status = EmbeddedSigningController.getPackDownloadStatus(jobId, c.Id, ENVELOPE_ID);
        System.assertEquals('Ready', status.get('status'));
        System.assertNotEquals(null, status.get('contentDocumentId'));
    }

    @isTest
    static void jobLogsErrorWhenDocuSignFails() {
        Case c = getCase();
        Test.setMock(HttpCalloutMock.class, new DocuSignPdfMock(401));

        Test.startTest();
        Id jobId = System.enqueueJob(new DocuSignPackDownloadJob(c.Id, ENVELOPE_ID));
        Test.stopTest();

        System.assertEquals(0, [SELECT COUNT() FROM ContentVersion
                                WHERE Title LIKE :(DocuSignPackDownloadJob.FILE_TITLE_PREFIX + '%')]);
        Map<String, Object> status = EmbeddedSigningController.getPackDownloadStatus(jobId, c.Id, ENVELOPE_ID);
        System.assertEquals('Failed', status.get('status'));
        System.assert(String.valueOf(status.get('message')).contains('401'), String.valueOf(status.get('message')));
    }

    @isTest
    static void startPackDownloadWithoutSentEnvelopeIsRejected() {
        Case c = getCase();
        Boolean thrown = false;
        try {
            EmbeddedSigningController.startPackDownload(c.Id);
        } catch (AuraHandledException e) {
            thrown = true;
        }
        System.assert(thrown, 'A Case without a sent envelope should be rejected');
    }

    @isTest
    static void startPackDownloadEnqueuesJob() {
        Case c = getCase();
        insert new dfsle__EnvelopeStatus__c(
            dfsle__SourceId__c = c.Id,
            dfsle__Status__c = 'Sent',
            dfsle__DocuSignId__c = ENVELOPE_ID
        );
        Test.setMock(HttpCalloutMock.class, new DocuSignPdfMock(200));

        Test.startTest();
        Map<String, String> started = EmbeddedSigningController.startPackDownload(c.Id);
        Test.stopTest();

        System.assertEquals(ENVELOPE_ID, started.get('envelopeId'));
        System.assertNotEquals(null, started.get('jobId'));
    }
}
